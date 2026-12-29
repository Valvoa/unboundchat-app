// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:collection';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:dio/dio.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/e2e/application/add_code_controller.dart';
import 'package:unboundchat/services/e2e/add_code_wire.dart';
import 'package:unboundchat/services/e2e/add_code_deadline.dart';
import 'package:unboundchat/services/e2e/device_profiles.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/e2e/protocol/trusted_add_auto.dart';
import 'package:unboundchat/services/e2e/trusted_add_auto_joiner.dart';
import 'package:unboundchat/services/e2e/trusted_add_auto_dispatch.dart';
import 'package:unboundchat/services/e2e/trusted_add_auto_relay.dart';
import 'package:unboundchat/services/e2e/trusted_add_auto_socket.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_mailbox.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

Map<String, dynamic> _copy(dynamic x) => protocolMap(jsonDecode(jsonEncode(x)));
final _v = _copy(
  jsonDecode(
    File('protocol/vectors/trusted-add-auto-v1-r7.json').readAsStringSync(),
  ),
);
final _a = _copy(
  jsonDecode(
    File(
      'protocol/vectors/trusted-add-auto-v1-r7-adapter.json',
    ).readAsStringSync(),
  ),
);
Future<Map<String, dynamic>> _signed(
  String kind,
  Map<String, dynamic> body, {
  String role = 'connector',
}) async {
  final key = await Ed25519().newKeyPairFromSeed(unhex(_v['seeds'][role]));
  try {
    return {
      'body': body,
      'signature': hex(
        (await Ed25519().sign(
          TrustedAddAuto.signaturePayload(kind, body),
          keyPair: key,
        )).bytes,
      ),
    };
  } finally {
    key.destroy();
  }
}

class _Remote implements HttpClientAdapter {
  Map<String, dynamic>? device, submission, challenge;
  int discoveryReads = 0, discoveryStatus = 200, terminalReads = 0;
  int emptyDiscoveries = 0;
  int ticketWaits = 0;
  Map<String, dynamic>? discoveryBody;
  bool discoveryTransportFailure = false;
  bool loseChain = false, commit = true;
  bool loseTicket = false, terminalBeforeProof = false;
  bool refuseCancelSend = false;
  String? refusal;
  void Function()? onHello;
  final ticketPackets = <String>[];
  final pairReplies = <String, Map<String, dynamic>>{};
  Map<String, dynamic>? savedTicket;
  String? savedPacket;
  final sent = <Map<String, dynamic>>[];
  final evidenceWaits = <int>[];
  Completer<void>? evidenceGate;
  final evidenceEntered = Completer<void>();
  Future<Map<String, dynamic>> ticket(Map<String, dynamic> packet) async {
    ticketPackets.add(canonicalString(packet));
    final encoded = canonicalString(packet);
    if (savedTicket != null) {
      if (encoded != savedPacket) protocolFail('idempotency_conflict');
      if (loseTicket) throw const SocketException('delivery_unknown');
      return _copy(savedTicket);
    }
    final vector = (_v['hpke'] as List).firstWhere(
      (h) => h['id'] == 'ticket_request',
    );
    final context = TrustedAddAuto.ticketHpkeContext(
      'request',
      vector['ticket_hash'],
      protocolMap(packet['header']),
    );
    final request = unpadAddCode(
      await hpkeOpen(
        await HpkeRecipient.fromSeed(unhex(vector['recipient_seed'])),
        unhex(packet['enc']),
        context['info']!,
        context['aad']!,
        unhex(packet['ciphertext']),
      ),
      4096,
    );
    device = _copy(request['body']['device']);
    final b = {
      ..._copy(_v['ticket_result']['body']),
      'request_id': packet['header']['request_id'],
      'device': device,
    };
    var result = <String, dynamic>{
      'body': b,
      'mac': await TrustedAddAuto.ticketResultMac(
        _v['ticket']['ticket_key'],
        b,
      ),
    };
    if (refusal != null) {
      final body = <String, dynamic>{
        ...TrustedAddAuto.mode,
        'group_id': _v['ticket']['group_id'],
        'request_id': request['body']['request_id'],
        'ticket_hash': await TrustedAddAuto.hash(_v['ticket']),
        'packet_hash': await TrustedAddAuto.hash(packet),
        'device': device,
        'state': 'refused',
        'reason': 'pair_used',
      };
      if (refusal == 'group') body['group_id'] = 'aa' * 16;
      if (refusal == 'packet') body['packet_hash'] = 'aa' * 32;
      if (refusal == 'device') body['device'] = _v['device'];
      final bootstrap = await HpkeRecipient.fromSeed(
        unhex(
          refusal == 'key' ? 'aa' * 32 : _a['loser_refusal']['bootstrap_seed'],
        ),
      );
      final shared = await bootstrap.agree(unhex(device!['enc_key']));
      final salt = await sha256([
        ...TrustedAddAuto.domainBytes('ticket-refusal-salt'),
        ...unhex(await TrustedAddAuto.hash(_v['ticket'])),
      ]);
      final key = await hkdfExpand(await hmacSha256(salt, shared), [
        ...TrustedAddAuto.domainBytes('ticket-refusal-key'),
        ...unhex(await TrustedAddAuto.hash(packet)),
      ], 32);
      result = {
        'body': body,
        'auth': hex(
          await hmacSha256(key, [
            ...TrustedAddAuto.domainBytes('ticket-refusal-auth'),
            ...canonical(body),
          ]),
        ),
      };
      if (refusal == 'auth') result['auth'] = '00' * 32;
    }
    final ctx = TrustedAddAuto.ticketHpkeContext(
      'result',
      vector['ticket_hash'],
      protocolMap(packet['header']),
    );
    final sealed = await hpkeSeal(
      unhex(device!['enc_key']),
      ctx['info']!,
      ctx['aad']!,
      padAddCode(result, 32768),
    );
    savedPacket = encoded;
    savedTicket = {
      'packet': {
        'header': packet['header'],
        'enc': hex(sealed.enc),
        'ciphertext': hex(sealed.ct),
      },
    };
    if (loseTicket) throw const SocketException('delivery_unknown');
    return _copy(savedTicket);
  }

  Future<Map<String, dynamic>> evidence(Map<String, dynamic> request) async {
    if (!evidenceEntered.isCompleted) evidenceEntered.complete();
    await evidenceGate?.future;
    if (terminalBeforeProof) {
      final terminal = await _signed('terminal-receipt', {
        ..._copy(_v['terminal']['body']),
        'transcript_hash': null,
        'plans': <Object?>[],
        'state': 'stale',
        'reason': 'stale_epoch',
      });
      final result = await _signed('evidence-result', {
        ..._copy(_v['evidence_result']['body']),
        'request': request['body'],
        'state': 'noncommitted',
        'terminal': terminal,
        for (final key in [
          'acceptance',
          'approval',
          'start',
          'plan',
          'list',
          'receipt',
          'label',
          'metadata',
          'event',
        ])
          key: null,
      });
      final ctx = await TrustedAddAuto.evidenceHpkeContext(request);
      final sealed = await hpkeSeal(
        unhex(device!['enc_key']),
        ctx['info']!,
        ctx['aad']!,
        padAddCode(result, 8192),
      );
      return {
        'type': 'add_auto_evidence_result',
        'request_id': request['body']['request_id'],
        'enc': hex(sealed.enc),
        'ciphertext': hex(sealed.ct),
      };
    }
    if (submission == null || !commit) {
      return {
        'type': 'add_auto_read_pending',
        'request_id': request['body']['request_id'],
      };
    }
    final ctx = protocolMap(submission!['acceptance']['body']);
    final approval = await _signed('auto-approve', {
      ...ctx,
      'acceptance_hash': await TrustedAddAuto.hash(submission!['acceptance']),
    }, role: 'owner');
    final start = await _signed('plan-start', {
      ...ctx,
      'acceptance_hash': await TrustedAddAuto.hash(submission!['acceptance']),
      'approval_hash': await TrustedAddAuto.hash(approval),
      'next_epoch': 2,
      'plan_id': _v['start']['body']['plan_id'],
    });
    final list = _copy(_v['successor']);
    final devices =
        (list['body']['devices'] as List)
            .where((d) => d['id'] != _v['device']['id'])
            .toList()
          ..add(device);
    devices.sort((a, b) => (a['id'] as String).compareTo(b['id']));
    list['body']['devices'] = devices;
    final key = await Ed25519().newKeyPairFromSeed(unhex(_v['seeds']['owner']));
    try {
      list['signature'] = hex(
        (await Ed25519().sign([
          ...domain('device-list'),
          ...canonical({'body': list['body'], 'signer': 'owner'}),
        ], keyPair: key)).bytes,
      );
    } finally {
      key.destroy();
    }
    final listHash = await TrustedAddAuto.hash(list);
    final plan = await _signed('plan-binding', {
      ...protocolMap(start['body']),
      'plan_start_hash': await TrustedAddAuto.hash(start),
      'list_hash': listHash,
    });
    final receipt = await _signed('commit-receipt', {
      ...ctx,
      'acceptance_hash': await TrustedAddAuto.hash(submission!['acceptance']),
      'approval_hash': await TrustedAddAuto.hash(approval),
      'plan_id': start['body']['plan_id'],
      'plan_binding_hash': await TrustedAddAuto.hash(plan),
      'epoch': 2,
      'list_hash': listHash,
      'state': 'committed',
    });
    final metadata = await _signed('device-metadata', {
      ..._copy(_v['metadata']['body']),
      'device': device,
      'transcript_hash': ctx['transcript_hash'],
      'label_hash': ctx['label_hash'],
      'list_hash': listHash,
      'name': submission!['label']['body']['name'],
      'platform': submission!['label']['body']['platform'],
    });
    final event = await _signed('device_added', {
      ..._copy(_v['event']['body']),
      'device': device,
      'transcript_hash': ctx['transcript_hash'],
      'list_hash': listHash,
      'metadata_hash': await TrustedAddAuto.hash(metadata),
      'receipt_hash': await TrustedAddAuto.hash(receipt),
    });
    final result = await _signed('evidence-result', {
      ..._copy(_v['evidence_result']['body']),
      'request': request['body'],
      'acceptance': submission!['acceptance'],
      'approval': approval,
      'label': submission!['label'],
      'start': start,
      'plan': plan,
      'list': list,
      'receipt': receipt,
      'metadata': metadata,
      'event': event,
    });
    final context = await TrustedAddAuto.evidenceHpkeContext(request);
    final sealed = await hpkeSeal(
      unhex(device!['enc_key']),
      context['info']!,
      context['aad']!,
      padAddCode(result, 65536),
    );
    return {
      'type': 'add_auto_evidence_result',
      'request_id': request['body']['request_id'],
      'enc': hex(sealed.enc),
      'ciphertext': hex(sealed.ct),
    };
  }

  @override
  Future<ResponseBody> fetch(
    RequestOptions r,
    Stream<Uint8List>? s,
    Future<void>? cancel,
  ) async {
    if (r.uri.path.endsWith('/ticket/terminal')) {
      terminalReads++;
      return ResponseBody.fromString(canonicalString({'pending': true}), 200);
    }
    if (r.uri.path.endsWith('/fetch')) {
      discoveryReads++;
      if (emptyDiscoveries > 0) {
        emptyDiscoveries--;
        return ResponseBody.fromString(
          canonicalString({'error': 'unavailable'}),
          404,
        );
      }
      if (discoveryTransportFailure) {
        throw DioException.connectionError(
          requestOptions: r,
          reason: 'synthetic_private_sentinel',
        );
      }
      if (discoveryBody != null) {
        return ResponseBody.fromString(
          canonicalString(discoveryBody),
          discoveryStatus,
        );
      }
    }
    final b = protocolMap(jsonDecode(r.data as String));
    if (r.uri.path.endsWith('/ticket/wait')) {
      ticketWaits++;
      return ResponseBody.fromString(
        canonicalString(await ticket(protocolMap(b['packet']))),
        200,
      );
    }
    if (b['type'] == 'add_auto_evidence_fetch') {
      evidenceWaits.add(b['wait_ms'] as int);
    }
    final result = r.uri.path.endsWith('/fetch')
        ? {
            'records': [_v['record']],
          }
        : await evidence(protocolMap(b['request']));
    return ResponseBody.fromString(canonicalString(result), 200);
  }

  @override
  void close({bool force = false}) {}
}

/// Local app fixture only: both genuine packets reach admission before either
/// result is released. This does not claim hosted fence/transaction milestones.
class _RaceRemote extends _Remote {
  final admitted = <String>[];
  final bothAdmitted = Completer<void>();
  final loser = _Remote()..refusal = 'valid';
  @override
  Future<Map<String, dynamic>> ticket(Map<String, dynamic> packet) async {
    final ctx = TrustedAddAuto.ticketHpkeContext(
      'request',
      await TrustedAddAuto.hash(_v['ticket']),
      protocolMap(packet['header']),
    );
    final request = unpadAddCode(
      await hpkeOpen(
        await HpkeRecipient.fromSeed(
          unhex(_a['loser_refusal']['bootstrap_seed']),
        ),
        unhex(packet['enc']),
        ctx['info']!,
        ctx['aad']!,
        unhex(packet['ciphertext']),
      ),
      4096,
    );
    await TrustedAddAuto.verifyTicketRequest(
      {'body': request['body'], 'signature': request['signature']},
      request['proof'],
      protocolMap(_v['ticket']),
      _v['now'],
    );
    final fingerprint = await TrustedAddAuto.hash(packet);
    if (!admitted.contains(fingerprint)) admitted.add(fingerprint);
    if (admitted.length == 2 && !bothAdmitted.isCompleted) {
      bothAdmitted.complete();
    }
    await bothAdmitted.future;
    return fingerprint == admitted.first
        ? super.ticket(packet)
        : loser.ticket(packet);
  }
}

class _Ticket implements AddAutoReadSocket {
  _Ticket(this.remote);
  final _Remote remote;
  late Map<String, dynamic> wait;
  @override
  void send(Map<String, dynamic> f) {
    wait = f;
  }

  @override
  Future<Map<String, dynamic>> next() =>
      remote.ticket(protocolMap(wait['packet']));
  @override
  Future<void> close() async {}
}

class _CutAfterChainPair extends _Pair {
  _CutAfterChainPair(super.remote);
  int sends = 0;

  @override
  void send(Map<String, dynamic> frame) {
    // A socket can close while the native ACK for the saved hello is held.
    if (++sends > 1) throw const SocketException('mailbox_closed');
    super.send(frame);
  }
}

class _Pair implements HermesMailboxSession {
  _Pair(this.remote);
  final _Remote remote;
  final _frames = StreamController<Map<String, dynamic>>();
  late final _reader = StreamIterator<Map<String, dynamic>>(_frames.stream);
  Future<void> _tail = Future.value();
  bool closed = false;
  Future<void> reply(String operation, Map<String, dynamic> body) async {
    final cacheId = operation == 'chain_result'
        ? body['request_id'] as String
        : 'challenge';
    final old = remote.pairReplies[cacheId];
    if (old != null) {
      _frames.add(_copy(old));
      return;
    }
    final predecessor = protocolMap(_v['predecessor']);
    final connector = protocolMap(predecessor['body']['connector']);
    final payload = {
      'kind': 'trusted_add_auto_v1',
      'revision': 7,
      'operation': operation,
      'body': body,
    };
    var bucket = 1024;
    while (bucket < canonical(payload).length + 4) {
      bucket *= 2;
    }
    final key = await Ed25519().newKeyPairFromSeed(
      unhex(_v['seeds']['connector']),
    );
    try {
      final envelope = await buildEnvelope(
        {
          'v': 1,
          'mode': 'e2e_v1',
          'binding': 'gw-vector',
          'epoch': 1,
          'sender': connector['id'],
          'seq': 1,
          'id': hex(randomBytes(16)),
          'time': _v['now'],
          'notify_class': 'silent',
          'bucket': bucket,
          'nonce': hex(randomBytes(12)),
          'recipients': [
            {'id': remote.device!['id'], 'key_id': remote.device!['key_id']},
          ],
        },
        payload,
        {
          'body': {
            ...protocolMap(predecessor['body']),
            'devices': [remote.device],
          },
        },
        (bytes) => Ed25519().sign(bytes, keyPair: key),
      );
      final frame = {
        'type': 'pair',
        'pair_id': _v['hello']['pair_id'],
        'envelope': envelope,
      };
      remote.pairReplies[cacheId] = frame;
      _frames.add(_copy(frame));
    } finally {
      key.destroy();
    }
  }

  Future<void> receive(Map<String, dynamic> frame) async {
    final predecessor = protocolMap(_v['predecessor']);
    final payload = protocolMap(
      await openEnvelope(
        protocolMap(frame['envelope']),
        predecessor['body']['connector']['id'],
        await HpkeRecipient.fromSeed(
          unhex(_a['chain_transport']['connector_decrypt_seed']),
        ),
        {
          'body': {
            ...protocolMap(predecessor['body']),
            'devices': [remote.device],
          },
        },
      ),
    );
    remote.sent.add(payload);
    final b = protocolMap(payload['body']);
    if (payload['operation'] == 'chain_request') {
      if (remote.loseChain) {
        await _frames.close();
        return;
      }
      await reply('chain_result', {
        ..._copy(b)..remove('device'),
        'lists': [_v['predecessor']],
        'more': false,
        'error': null,
      });
    } else if (payload['operation'] == 'hello') {
      remote.onHello?.call();
      final transcript = await TrustedAddAuto.transcript(
        protocolMap(_v['offer']),
        remote.device!,
        b['device_nonce'],
        _v['connector_nonce'],
      );
      final values = await TrustedAddAuto.pairValues(
        transcript,
        _v['offer']['body']['invitation']['body']['qr']['secret'],
      );
      remote.challenge = {
        'transcript': transcript,
        'connector_proof': values['connector_proof'],
        'connector_signature': (await _signed(
          'pair-transcript',
          transcript,
        ))['signature'],
      };
      await reply('challenge', remote.challenge!);
    } else if (payload['operation'] == 'accept') {
      remote.submission = b;
    }
  }

  @override
  void send(Map<String, dynamic> f) {
    if (remote.refuseCancelSend) throw const SocketException('synthetic');
    _tail = _tail.then((_) => receive(f));
  }

  @override
  Future<Map<String, dynamic>> next() async {
    if (!await _reader.moveNext()) {
      throw const FormatException('delivery_unknown');
    }
    return _reader.current;
  }

  @override
  Future<void> close() async {
    if (closed) return;
    closed = true;
    await _reader.cancel();
    unawaited(_frames.close());
  }

  @override
  Future<void> publish(List<int> e) async => throw UnimplementedError();
  @override
  Future<List<int>?> blob(
    String m,
    String f,
    int i, {
    List<int>? sealed,
  }) async => throw UnimplementedError();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    await SecureProtocolStore.wipeIdentity(
      const LocalDataIdentity.guest(),
      const FlutterSecureStorage(),
    );
  });
  test('retires a Pair socket when send fails before the next read', () async {
    SecureProtocolStore store(String id) => SecureProtocolStore(
      identity: const LocalDataIdentity.guest(),
      binding: id,
      requireCurrent: () {},
    );
    final remote = _Remote();
    final relay = TrustedAddAutoRelay(
      origin: Uri.parse(_v['ticket']['origin']),
      enabled: true,
      dio: Dio()..httpClientAdapter = remote,
    );
    final sockets = <_Pair>[];
    var installed = 0;
    final joiner = TrustedAddAutoJoiner(
      local: store('gw-add-code-local'),
      storeFor: store,
      keysFor: (id) => BindingKeys(store(id).related(ProtocolRecord.authority)),
      relay: relay,
      connect: (_, _) async {
        final socket = sockets.isEmpty
            ? _CutAfterChainPair(remote)
            : _Pair(remote);
        sockets.add(socket);
        return socket;
      },
      install: (_, _, _) async => installed++,
      removeRevokedBinding: (_) async => fail('no installed binding'),
      readProfile: () async =>
          LocalDeviceProfile('Private test phone', 'android'),
      now: () => _v['now'],
      automatic: false,
    );
    addTearDown(() async {
      await joiner.close();
      relay.close();
    });
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);

    await joiner.submit(_v['code']);
    expect(joiner.view.phase, AddCodePhase.unknown);
    expect(
      logs.any(
        (line) =>
            line.contains('event=add_auto.install.degraded') &&
            line.contains('errorRuntimeType=SocketException') &&
            line.contains('errorCode=delivery_unknown'),
      ),
      true,
    );
    await joiner.check();
    expect(sockets.first.closed, true);
    expect(sockets, hasLength(2));
    expect(joiner.view.phase, AddCodePhase.added);
    expect(installed, 1);
    expect(remote.ticketPackets.toSet(), hasLength(1));
    expect(remote.evidenceWaits, isNotEmpty);
    expect(remote.sent.where((p) => p['operation'] == 'accept'), hasLength(1));
  });
  for (final cancel in [false, true]) {
    test('empty discovery during connector recovery, cancel=$cancel', () async {
      SecureProtocolStore store(String id) => SecureProtocolStore(
        identity: const LocalDataIdentity.guest(),
        binding: id,
        requireCurrent: () {},
      );
      final remote = _Remote()..emptyDiscoveries = 2;
      final relay = TrustedAddAutoRelay(
        origin: Uri.parse(_v['ticket']['origin']),
        enabled: true,
        dio: Dio()..httpClientAdapter = remote,
      );
      var installed = 0;
      final joiner = TrustedAddAutoJoiner(
        local: store('gw-add-code-local'),
        storeFor: store,
        keysFor: (id) =>
            BindingKeys(store(id).related(ProtocolRecord.authority)),
        relay: relay,
        connect: (_, _) async => _Pair(remote),
        install: (_, _, _) async => installed++,
        removeRevokedBinding: (_) async => fail('no installed binding'),
        readProfile: () async =>
            LocalDeviceProfile('Private test phone', 'android'),
        now: () => _v['now'],
        automatic: false,
      );
      addTearDown(() async {
        await joiner.close();
        relay.close();
      });
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final work = joiner.submit(_v['code']);
      if (cancel) {
        while (remote.discoveryReads == 0) {
          await Future<void>.delayed(Duration.zero);
        }
        await joiner.reject(mismatch: false);
      }
      await work;
      if (cancel) {
        expect(joiner.view.phase, AddCodePhase.rejected);
        expect(installed, 0);
        expect(remote.ticketPackets, isEmpty);
        expect(remote.discoveryReads, 1);
      } else {
        expect(joiner.view.phase, AddCodePhase.added);
        expect(installed, 1);
        expect(remote.discoveryReads, 3);
        expect(remote.ticketPackets, hasLength(1));
      }
      expect(logs.join(), contains('event=add_auto.discover.degraded'));
      expect(logs.join(), contains('errorCode=unavailable'));
    });
  }
  test(
    'profile lookup overlaps the challenge exchange after verified chain',
    () async {
      SecureProtocolStore store(String id) => SecureProtocolStore(
        identity: const LocalDataIdentity.guest(),
        binding: id,
        requireCurrent: () {},
      );
      var readingProfile = false, overlapped = false;
      var ticketSockets = 0;
      final remote = _Remote()..onHello = () => overlapped = readingProfile;
      final relay = TrustedAddAutoRelay(
        origin: Uri.parse(_v['ticket']['origin']),
        enabled: true,
        dio: Dio()..httpClientAdapter = remote,
        socketConnect: (_) async {
          ticketSockets++;
          return _Ticket(remote);
        },
      );
      final b = TrustedAddAutoJoiner(
        local: store('gw-add-code-local'),
        storeFor: store,
        keysFor: (id) =>
            BindingKeys(store(id).related(ProtocolRecord.authority)),
        relay: relay,
        connect: (_, _) async => _Pair(remote),
        install: (_, _, _) async {},
        removeRevokedBinding: (_) async => fail('no removal'),
        readProfile: () async {
          readingProfile = true;
          return LocalDeviceProfile('synthetic_private_sentinel', 'android');
        },
        now: () => _v['now'],
        automatic: false,
      );
      addTearDown(() async {
        await b.close();
        relay.close();
      });
      await b.submit(_v['code']);
      expect(b.view.phase, AddCodePhase.added);
      expect(overlapped, true);
      expect(remote.ticketWaits, 1);
      expect(
        ticketSockets,
        0,
        reason: 'HTTP admission needs no socket upgrade',
      );
      expect(
        remote.terminalReads,
        0,
        reason: 'first live admission does not await a recovery-only read',
      );
      expect(remote.evidenceWaits, isNotEmpty);
      expect(remote.evidenceWaits.toSet(), {25000});
    },
  );

  for (final refuseSend in [false, true]) {
    test(
      'live rejection sends cancellation while terminal evidence is held: $refuseSend',
      () async {
        SecureProtocolStore store(String id) => SecureProtocolStore(
          identity: const LocalDataIdentity.guest(),
          binding: id,
          requireCurrent: () {},
        );
        final remote = _Remote()..evidenceGate = Completer<void>();
        final relay = TrustedAddAutoRelay(
          origin: Uri.parse(_v['ticket']['origin']),
          enabled: true,
          dio: Dio()..httpClientAdapter = remote,
          socketConnect: (_) async => _Ticket(remote),
        );
        final b = TrustedAddAutoJoiner(
          local: store('gw-add-code-local'),
          storeFor: store,
          keysFor: (id) =>
              BindingKeys(store(id).related(ProtocolRecord.authority)),
          relay: relay,
          connect: (_, _) async => _Pair(remote),
          install: (_, _, _) async => fail('rejected intent cannot install'),
          removeRevokedBinding: (_) async => fail('no removal'),
          readProfile: () async => LocalDeviceProfile('synthetic', 'android'),
          now: () => _v['now'],
          automatic: false,
        );
        final submission = b.submit(_v['code']);
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        try {
          await remote.evidenceEntered.future;
          remote.refuseCancelSend = refuseSend;
          await b.reject(mismatch: false);
          expect(b.view.phase, AddCodePhase.rejected);
          for (var i = 0; i < 100; i++) {
            if (remote.sent.any((p) => p['operation'] == 'cancel')) break;
            await Future<void>.delayed(Duration.zero);
          }
          if (refuseSend) {
            expect(
              logs.any(
                (line) =>
                    line.contains('event=add_auto.cancel.degraded') &&
                    line.contains('errorRuntimeType=SocketException') &&
                    line.contains('errorCode=delivery_unknown'),
              ),
              true,
            );
          } else {
            expect(remote.sent.any((p) => p['operation'] == 'cancel'), true);
          }
        } finally {
          remote.evidenceGate!.complete();
          await submission;
          await b.close();
          relay.close();
          AppLogger.instance.clearSessionSink();
        }
      },
    );
  }

  for (final restart in [false, true]) {
    for (final later in ['empty', 'unsupported', 'malformed', 'transport']) {
      test(
        'accepted r7 never rediscovers or falls back: $later restart=$restart',
        () async {
          SecureProtocolStore store(String id) => SecureProtocolStore(
            identity: const LocalDataIdentity.guest(),
            binding: id,
            requireCurrent: () {},
          );
          final logs = <String>[];
          AppLogger.instance.installSessionSink(logs.add);
          addTearDown(AppLogger.instance.clearSessionSink);
          final remote = _Remote()..loseChain = true;
          final relay = TrustedAddAutoRelay(
            origin: Uri.parse(_v['ticket']['origin']),
            enabled: true,
            dio: Dio()..httpClientAdapter = remote,
            socketConnect: (_) async => _Ticket(remote),
          );
          addTearDown(relay.close);
          var installed = 0;
          TrustedAddAutoDispatch dispatch() => TrustedAddAutoDispatch(
            legacy: _NoLegacy(),
            owner: false,
            available: () async => true,
            savedAuto: () async =>
                (await store(
                  'gw-add-code-local',
                ).readRecord()).snapshot?['r7Joining'] !=
                null,
            savedLegacy: () async => false,
            makeAuto: () => TrustedAddAutoJoiner(
              local: store('gw-add-code-local'),
              storeFor: store,
              keysFor: (id) =>
                  BindingKeys(store(id).related(ProtocolRecord.authority)),
              relay: relay,
              connect: (_, _) async => _Pair(remote),
              install: (_, _, _) async => installed++,
              removeRevokedBinding: (_) async => fail('no revoke'),
              readProfile: () async =>
                  LocalDeviceProfile('synthetic_private_sentinel', 'android'),
              now: () => _v['now'],
              automatic: false,
            ),
          );
          var b = dispatch();
          await b.submit(_v['code']);
          expect(b.view.phase, AddCodePhase.unknown);
          final joining = (await store(
            'gw-add-code-local',
          ).readSnapshot())['r7Joining'];
          final packet = (await store(
            joining['keyBinding'],
          ).readSnapshot())['addAuto']['packet'];
          remote.discoveryStatus = later == 'empty'
              ? 404
              : later == 'unsupported'
              ? 400
              : 200;
          remote.discoveryBody = later == 'empty'
              ? {'error': 'unavailable'}
              : later == 'unsupported'
              ? {'error': 'unsupported_operation'}
              : {'records': []};
          remote.discoveryTransportFailure = later == 'transport';
          if (restart) {
            await b.close();
            b = dispatch();
            await b.start();
          }
          await b.submit(_v['code']);
          expect(remote.discoveryReads, 1);
          expect(
            (await store('gw-add-code-local').readSnapshot())['joining'],
            isNull,
          );
          expect(
            (await store(
              joining['keyBinding'],
            ).readSnapshot())['addAuto']['packet'],
            packet,
          );
          remote.loseChain = false;
          await b.check();
          expect(b.view.phase, AddCodePhase.added);
          expect(installed, 1);
          expect(remote.discoveryReads, 1);
          expect(logs.join(), isNot(contains('synthetic_private_sentinel')));
          await b.close();
        },
      );
    }
  }
  test(
    'flag-off reconnect recovers the exact admitted ticket before chain',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      SecureProtocolStore store(String id) => SecureProtocolStore(
        identity: const LocalDataIdentity.guest(),
        binding: id,
        requireCurrent: () {},
      );
      final remote = _Remote()..loseTicket = true;
      TrustedAddAutoRelay relay(bool enabled) => TrustedAddAutoRelay(
        origin: Uri.parse(_v['ticket']['origin']),
        enabled: enabled,
        dio: Dio()..httpClientAdapter = remote,
        socketConnect: (_) async => _Ticket(remote),
      );
      TrustedAddAutoJoiner joiner(TrustedAddAutoRelay relay) =>
          TrustedAddAutoJoiner(
            local: store('gw-add-code-local'),
            storeFor: store,
            keysFor: (id) =>
                BindingKeys(store(id).related(ProtocolRecord.authority)),
            relay: relay,
            connect: (_, _) async => fail('creation fenced'),
            install: (_, _, _) async => fail('no commit'),
            removeRevokedBinding: (_) async => fail('no installed binding'),
            now: () => _v['now'],
            automatic: false,
          );
      final firstRelay = relay(true);
      final first = joiner(firstRelay);
      await first.submit(_v['code']);
      final saved = (await store(
        'gw-add-code-local',
      ).readSnapshot())['r7Joining'];
      final packet = (await store(
        saved['keyBinding'],
      ).readSnapshot())['addAuto']['packet'];
      expect(first.view.phase, AddCodePhase.unknown);
      await first.close();
      firstRelay.close();
      remote
        ..loseTicket = false
        ..terminalBeforeProof = true;
      final recoveryRelay = relay(false);
      final recovery = joiner(recoveryRelay);
      addTearDown(() async {
        await recovery.close();
        recoveryRelay.close();
      });
      await recovery.start();
      final op = (await store(saved['keyBinding']).readSnapshot())['addAuto'];
      expect(op['state'], 'noncommitted');
      expect(recovery.view.isTerminal, true);
      expect(recovery.view.outcome, AddCodeOutcome.refused);
      expect(op['nonce'], isNull);
      expect(remote.ticketPackets.toSet(), {canonicalString(packet)});
      expect(remote.sent, isEmpty);
      expect(logs.join(), contains('event=add_auto.install.ok'));
    },
  );
  test(
    'chain refusal cannot starve verified terminal observation on retry',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      SecureProtocolStore store(String id) => SecureProtocolStore(
        identity: const LocalDataIdentity.guest(),
        binding: id,
        requireCurrent: () {},
      );
      final remote = _Remote()..loseChain = true;
      TrustedAddAutoRelay relay(bool enabled) => TrustedAddAutoRelay(
        origin: Uri.parse(_v['ticket']['origin']),
        enabled: enabled,
        dio: Dio()..httpClientAdapter = remote,
        socketConnect: (_) async => _Ticket(remote),
      );
      TrustedAddAutoJoiner joiner(TrustedAddAutoRelay relay) =>
          TrustedAddAutoJoiner(
            local: store('gw-add-code-local'),
            storeFor: store,
            keysFor: (id) =>
                BindingKeys(store(id).related(ProtocolRecord.authority)),
            relay: relay,
            connect: (_, _) async => _Pair(remote),
            install: (_, _, _) async => fail('no commit'),
            removeRevokedBinding: (_) async => fail('no installed binding'),
            now: () => _v['now'],
            automatic: false,
          );
      final firstRelay = relay(true);
      final first = joiner(firstRelay);
      await first.submit(_v['code']);
      final saved = (await store(
        'gw-add-code-local',
      ).readSnapshot())['r7Joining'];
      final packet = (await store(
        saved['keyBinding'],
      ).readSnapshot())['addAuto']['packet'];
      expect(first.view.phase, AddCodePhase.unknown);

      remote
        ..loseChain = true
        ..terminalBeforeProof = true;
      final recoveryRelay = firstRelay;
      final recovery = first;
      addTearDown(() async {
        await recovery.close();
        recoveryRelay.close();
      });
      await recovery.check();
      final op = (await store(saved['keyBinding']).readSnapshot())['addAuto'];
      expect(op['state'], 'noncommitted');
      expect(recovery.view.isTerminal, true);
      expect(recovery.view.outcome, AddCodeOutcome.refused);
      expect(op['nonce'], isNull);
      expect(remote.ticketPackets.toSet(), {canonicalString(packet)});
      expect(
        remote.sent.where((p) => p['operation'] == 'chain_request'),
        hasLength(1),
      );
      expect(logs.join(), contains('event=add_auto.install.ok'));
    },
  );
  test(
    'rejected pre-context packet recovers read and cancel without positive work',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      SecureProtocolStore store(String id) => SecureProtocolStore(
        identity: const LocalDataIdentity.guest(),
        binding: id,
        requireCurrent: () {},
      );
      final remote = _Remote()..loseTicket = true;
      TrustedAddAutoRelay relay(bool enabled) => TrustedAddAutoRelay(
        origin: Uri.parse(_v['ticket']['origin']),
        enabled: enabled,
        dio: Dio()..httpClientAdapter = remote,
        socketConnect: (_) async => _Ticket(remote),
      );
      TrustedAddAutoJoiner joiner(TrustedAddAutoRelay relay) =>
          TrustedAddAutoJoiner(
            local: store('gw-add-code-local'),
            storeFor: store,
            keysFor: (id) =>
                BindingKeys(store(id).related(ProtocolRecord.authority)),
            relay: relay,
            connect: (_, _) async => _Pair(remote),
            install: (_, _, _) async => fail('no commit'),
            removeRevokedBinding: (_) async => fail('no installed binding'),
            now: () => _v['now'],
            automatic: false,
          );
      final firstRelay = relay(true);
      final first = joiner(firstRelay);
      await first.submit(_v['code']);
      final saved = (await store(
        'gw-add-code-local',
      ).readSnapshot())['r7Joining'];
      final packet = (await store(
        saved['keyBinding'],
      ).readSnapshot())['addAuto']['packet'];
      expect(first.view.phase, AddCodePhase.unknown);
      // A saved Round-8 operation has no public terminal anchor.
      await store(saved['keyBinding']).transaction((s) async {
        s['addAuto'].remove('terminalAnchor');
      });
      await first.reject(mismatch: false);
      final rejected = (await store(
        saved['keyBinding'],
      ).readSnapshot())['addAuto'];
      expect(rejected['cancelRecovery'], isNotNull);
      expect(rejected['packet'], isNull);
      await first.close();
      firstRelay.close();
      remote
        ..loseTicket = false
        ..terminalBeforeProof = true;
      final recoveryRelay = relay(false);
      final recovery = joiner(recoveryRelay);
      addTearDown(() async {
        await recovery.close();
        recoveryRelay.close();
      });
      await recovery.start();
      final op = (await store(saved['keyBinding']).readSnapshot())['addAuto'];
      expect(op['state'], 'noncommitted');
      expect(recovery.view.isTerminal, true);
      expect(recovery.view.outcome, AddCodeOutcome.refused);
      expect(op['cancelRecovery'], isNull);
      expect(op['cancelPacket'], isNotNull);
      expect(op['nonce'], isNull);
      expect(remote.ticketPackets.toSet(), {canonicalString(packet)});
      expect(remote.sent.where((p) => p['operation'] != 'cancel'), isEmpty);
      expect(logs.join(), contains('event=add_auto.install.ok'));
    },
  );
  test(
    'archived rejected ticket material expires without network or authority',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      SecureProtocolStore store(String id) => SecureProtocolStore(
        identity: const LocalDataIdentity.guest(),
        binding: id,
        requireCurrent: () {},
      );
      var clock = _v['now'] as int;
      final remote = _Remote()..loseTicket = true;
      TrustedAddAutoRelay relay(bool enabled) => TrustedAddAutoRelay(
        origin: Uri.parse(_v['ticket']['origin']),
        enabled: enabled,
        dio: Dio()..httpClientAdapter = remote,
        socketConnect: (_) async => _Ticket(remote),
      );
      TrustedAddAutoJoiner joiner(TrustedAddAutoRelay relay) =>
          TrustedAddAutoJoiner(
            local: store('gw-add-code-local'),
            storeFor: store,
            keysFor: (id) =>
                BindingKeys(store(id).related(ProtocolRecord.authority)),
            relay: relay,
            connect: (_, _) async => _Pair(remote),
            install: (_, _, _) async => fail('no commit'),
            removeRevokedBinding: (_) async => fail('no installed binding'),
            now: () => clock,
            automatic: false,
          );
      final firstRelay = relay(true);
      final first = joiner(firstRelay);
      await first.submit(_v['code']);
      final saved = (await store(
        'gw-add-code-local',
      ).readSnapshot())['r7Joining'];
      expect(first.view.phase, AddCodePhase.unknown);
      // A saved Round-8 operation has no public terminal anchor.
      await store(saved['keyBinding']).transaction((s) async {
        s['addAuto'].remove('terminalAnchor');
      });
      await first.reject(mismatch: false);
      final rejected = (await store(
        saved['keyBinding'],
      ).readSnapshot())['addAuto'];
      expect(rejected['cancelRecovery'], isNotNull);
      expect(rejected['packet'], isNull);
      await first.newCode();
      firstRelay.close();
      clock += 800000;
      final before = remote.ticketPackets.length;
      final recoveryRelay = relay(false);
      final recovery = joiner(recoveryRelay);
      addTearDown(() async {
        await recovery.close();
        recoveryRelay.close();
      });
      await recovery.start();
      final until = Stopwatch()..start();
      while ((await store(
                saved['keyBinding'],
              ).readSnapshot())['addAuto']['cancelRecovery'] !=
              null &&
          until.elapsedMilliseconds < 1500) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      final op = (await store(saved['keyBinding']).readSnapshot())['addAuto'];
      expect(op['cancelRecovery'], isNull);
      expect(op['fence'], 'user_cancelled');
      expect(op['intent'], isNull);
      expect(op['state'], 'rejection_pending');
      expect(remote.ticketPackets.length, before);
      expect(remote.sent, isEmpty);
      expect(logs.join(), contains('event=add_auto.cleanup.ok'));
      expect(logs.join(), contains('errorCode=outcome_unknown'));
      expect(recovery.view.phase, AddCodePhase.entering);
    },
  );
  test(
    'archived rejected context cannot terminalize a newer foreground join',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      SecureProtocolStore store(String id) => SecureProtocolStore(
        identity: const LocalDataIdentity.guest(),
        binding: id,
        requireCurrent: () {},
      );
      final remote = _Remote()..loseTicket = true;
      TrustedAddAutoRelay relay(bool enabled) => TrustedAddAutoRelay(
        origin: Uri.parse(_v['ticket']['origin']),
        enabled: enabled,
        dio: Dio()..httpClientAdapter = remote,
        socketConnect: (_) async => _Ticket(remote),
      );
      TrustedAddAutoJoiner joiner(TrustedAddAutoRelay relay) =>
          TrustedAddAutoJoiner(
            local: store('gw-add-code-local'),
            storeFor: store,
            keysFor: (id) =>
                BindingKeys(store(id).related(ProtocolRecord.authority)),
            relay: relay,
            connect: (_, _) async => _Pair(remote),
            install: (_, _, _) async => fail('no commit'),
            removeRevokedBinding: (_) async => fail('no installed binding'),
            now: () => _v['now'],
            automatic: false,
          );
      final firstRelay = relay(true);
      final first = joiner(firstRelay);
      await first.submit(_v['code']);
      final saved = (await store(
        'gw-add-code-local',
      ).readSnapshot())['r7Joining'];
      final packet = (await store(
        saved['keyBinding'],
      ).readSnapshot())['addAuto']['packet'];
      expect(first.view.phase, AddCodePhase.unknown);
      // A saved Round-8 operation has no public terminal anchor.
      await store(saved['keyBinding']).transaction((s) async {
        s['addAuto'].remove('terminalAnchor');
      });
      await first.reject(mismatch: false);
      final rejected = (await store(
        saved['keyBinding'],
      ).readSnapshot())['addAuto'];
      expect(rejected['cancelRecovery'], isNotNull);
      expect(rejected['packet'], isNull);
      await first.newCode();
      firstRelay.close();
      remote
        ..loseTicket = false
        ..terminalBeforeProof = true
        ..evidenceGate = Completer<void>();
      final recoveryRelay = relay(false);
      final recovery = joiner(recoveryRelay);
      addTearDown(() async {
        await recovery.close();
        recoveryRelay.close();
      });
      await recovery.start();
      await remote.evidenceEntered.future;
      await store('gw-add-code-local').transaction((s) async {
        s['r7Joining'] = <String, dynamic>{
          'group': 'aa' * 16,
          'terminal': false,
        };
      });
      remote.evidenceGate!.complete();
      final until = Stopwatch()..start();
      while ((await store(
                saved['keyBinding'],
              ).readSnapshot())['addAuto']['state'] !=
              'noncommitted' &&
          until.elapsedMilliseconds < 1500) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(
        (await store(
          'gw-add-code-local',
        ).readSnapshot())['r7Joining']['terminal'],
        false,
      );
      final op = (await store(saved['keyBinding']).readSnapshot())['addAuto'];
      expect(op['state'], 'noncommitted');
      expect(recovery.view.phase, AddCodePhase.entering);

      expect(op['cancelRecovery'], isNull);
      expect(op['cancelPacket'], isNotNull);
      expect(op['nonce'], isNull);
      expect(remote.ticketPackets.toSet(), {canonicalString(packet)});
      expect(remote.sent.where((p) => p['operation'] != 'cancel'), isEmpty);
      expect(logs.join(), contains('event=add_auto.install.ok'));
    },
  );
  test(
    'saved scan without a selected packet never recreates its lost witness',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      SecureProtocolStore store(String id) => SecureProtocolStore(
        identity: const LocalDataIdentity.guest(),
        binding: id,
        requireCurrent: () {},
      );
      final local = store('gw-add-code-local');
      await local.transaction(
        (s) async => s['r7Joining'] = {
          'keyBinding': 'gw-lost-scan',
          'group': _v['ticket']['group_id'],
          'ticket': _v['ticket'],
          'rejection': null,
          'terminal': false,
        },
      );
      final remote = _Remote();
      final relay = TrustedAddAutoRelay(
        origin: Uri.parse(_v['ticket']['origin']),
        enabled: true,
        dio: Dio()..httpClientAdapter = remote,
        socketConnect: (_) async => fail('no admitted packet'),
      );
      final b = TrustedAddAutoJoiner(
        local: local,
        storeFor: store,
        keysFor: (id) =>
            BindingKeys(store(id).related(ProtocolRecord.authority)),
        relay: relay,
        connect: (_, _) async => fail('no scan witness'),
        install: (_, _, _) async => fail('no commit'),
        removeRevokedBinding: (_) async {},
        automatic: false,
        now: () => _v['now'],
      );
      addTearDown(() async {
        await b.close();
        relay.close();
      });
      await b.start();
      final saved = (await local.readSnapshot())['r7Joining'];
      expect(saved['creationDisabled'], true);
      expect(saved['ticket'], isNull);
      expect(b.view.isTerminal, true);
      expect(b.view.outcome, AddCodeOutcome.refused);
      expect(
        (await store('gw-lost-scan').readRecord()).snapshot?['addAuto'],
        isNull,
      );
      expect(
        (await store(
          'gw-lost-scan',
        ).related(ProtocolRecord.authority).readRecord()).snapshot,
        isNull,
      );
      expect(remote.ticketPackets, isEmpty);
      expect(logs.join(), contains('errorCode=pair_expired'));
    },
  );
  for (final boundary in [
    'selection',
    'context',
    'chain',
    'expired_selection',
    'retention_selection',
  ]) {
    test(
      'lost scan witness at $boundary reconciles without positive work',
      () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        SecureProtocolStore store(String id) => SecureProtocolStore(
          identity: const LocalDataIdentity.guest(),
          binding: id,
          requireCurrent: () {},
        );
        var time = _v['now'] as int;
        final remote = _Remote()
          ..loseTicket = boundary.endsWith('selection')
          ..loseChain = !boundary.endsWith('selection');
        final relay = TrustedAddAutoRelay(
          origin: Uri.parse(_v['ticket']['origin']),
          enabled: true,
          dio: Dio()..httpClientAdapter = remote,
          socketConnect: (_) async => _Ticket(remote),
        );
        TrustedAddAutoJoiner actor() => TrustedAddAutoJoiner(
          local: store('gw-add-code-local'),
          storeFor: store,
          keysFor: (id) =>
              BindingKeys(store(id).related(ProtocolRecord.authority)),
          relay: relay,
          connect: (_, _) async => _Pair(remote),
          automatic: false,
          now: () => time,
          install: (_, _, _) async => fail('no commit'),
          removeRevokedBinding: (_) async => fail('no installed binding'),
        );
        final first = actor();
        await first.submit(_v['code']);
        final joining = (await store(
          'gw-add-code-local',
        ).readSnapshot())['r7Joining'];
        final provisional = store(joining['keyBinding']);
        if (boundary == 'context') {
          await provisional.transaction((s) async {
            s['addAuto'].remove('chainRequest');
          });
        }
        AddCodeDeadline.invalidateAll();
        if (boundary == 'expired_selection') time += 130000;
        if (boundary == 'retention_selection') time += 800000;
        await first.close();
        final positiveBefore = remote.sent
            .where((p) => p['operation'] != 'cancel')
            .length;
        remote
          ..loseTicket = false
          ..loseChain = false
          ..terminalBeforeProof = true;
        final restored = actor();
        addTearDown(() async {
          await restored.close();
          relay.close();
        });
        await restored.start();
        final op = (await provisional.readSnapshot())['addAuto'];
        expect(op['creationDisabled'], true);
        expect(
          op['state'],
          boundary.endsWith('selection') ? 'selected' : 'noncommitted',
        );
        expect(op['nonce'], isNull);
        expect(
          remote.sent.where((p) => p['operation'] != 'cancel').length,
          positiveBefore,
        );
        expect(restored.view.isTerminal, !boundary.endsWith('selection'));
        expect(
          restored.view.outcome,
          boundary.endsWith('selection')
              ? AddCodeOutcome.pending
              : AddCodeOutcome.refused,
        );
        if (boundary == 'retention_selection') {
          expect(logs.join(), contains('errorCode=outcome_unknown'));
        }
        expect(logs.join(), contains('phase=recovery'));
        expect(logs.join(), contains('errorCode=pair_expired'));
      },
    );
  }
  for (final persist in [false, true]) {
    test(
      'complete chain native write interruption recovers, persisted=$persist',
      () async {
        SecureProtocolStore store(String id) => SecureProtocolStore(
          identity: const LocalDataIdentity.guest(),
          binding: id,
          requireCurrent: () {},
        );
        BindingKeys keys(String id) =>
            BindingKeys(store(id).related(ProtocolRecord.authority));
        final remote = _Remote();
        final relay = TrustedAddAutoRelay(
          origin: Uri.parse(_v['ticket']['origin']),
          enabled: true,
          dio: Dio()..httpClientAdapter = remote,
          socketConnect: (_) async => _Ticket(remote),
        );
        addTearDown(relay.close);
        var installed = 0;
        TrustedAddAutoJoiner joiner() => TrustedAddAutoJoiner(
          local: store('gw-add-code-local'),
          storeFor: store,
          keysFor: keys,
          relay: relay,
          connect: (_, _) async => _Pair(remote),
          install: (_, _, _) async => installed++,
          removeRevokedBinding: (_) async => fail('not installed'),
          now: () => _v['now'],
          automatic: false,
          readProfile: () async =>
              LocalDeviceProfile('Private test phone', 'android'),
        );
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final values = _ChainAckLossValues(
          await const FlutterSecureStorage().readAll(),
          persist: persist,
        );
        FlutterSecureStorage.setMockInitialValues(values);
        final first = joiner();
        await first.submit(_v['code']);
        expect(values.interrupted, true);
        expect(installed, 0);
        expect(first.view.phase, AddCodePhase.unknown);
        expect(logs.join(), contains('errorCode=local_store_failed'));
        final saved = (await store(
          'gw-add-code-local',
        ).readSnapshot())['r7Joining'];
        final op = (await store(saved['keyBinding']).readSnapshot())['addAuto'];
        expect(op['nonce'], isNull);
        expect(op['chainComplete'] == true, persist);
        await first.close();
        final restored = joiner();
        addTearDown(restored.close);
        await restored.start();
        expect(restored.view.phase, AddCodePhase.added);
        expect(installed, 1);
        expect(remote.ticketPackets.toSet(), hasLength(1));
        expect(
          remote.sent.where((p) => p['operation'] == 'accept'),
          hasLength(1),
        );
      },
    );
  }
  test(
    'two admitted app joiners: one installed, one immediately refused',
    () async {
      SecureProtocolStore store(String id) => SecureProtocolStore(
        identity: const LocalDataIdentity.guest(),
        binding: id,
        requireCurrent: () {},
      );
      final remote = _RaceRemote();
      final relay = TrustedAddAutoRelay(
        origin: Uri.parse(_v['ticket']['origin']),
        enabled: true,
        dio: Dio()..httpClientAdapter = remote,
        socketConnect: (_) async => _Ticket(remote),
      );
      addTearDown(relay.close);
      var installed = 0;
      TrustedAddAutoJoiner joiner(String id) => TrustedAddAutoJoiner(
        local: store(id),
        storeFor: store,
        keysFor: (id) =>
            BindingKeys(store(id).related(ProtocolRecord.authority)),
        relay: relay,
        connect: (_, _) async => _Pair(remote),
        install: (_, _, _) async => installed++,
        removeRevokedBinding: (_) async => fail('no previous binding'),
        readProfile: () async =>
            LocalDeviceProfile('Private test phone', 'android'),
        now: () => _v['now'],
        automatic: false,
      );
      final b1 = joiner('gw-joiner-one'), b2 = joiner('gw-joiner-two');
      addTearDown(b1.close);
      addTearDown(b2.close);
      await Future.wait([b1.submit(_v['code']), b2.submit(_v['code'])]);
      expect(remote.bothAdmitted.isCompleted, isTrue);
      expect(remote.admitted, hasLength(2));
      expect(installed, 1);
      final winner = b1.view.phase == AddCodePhase.added ? b1 : b2;
      final loser = identical(winner, b1) ? b2 : b1;
      expect(winner.view.outcome, AddCodeOutcome.confirmed);
      expect(loser.view.isTerminal, isTrue);
      expect(loser.view.endReason?.name, 'codeAlreadyUsed');
      expect(
        remote.sent.where((p) => p['operation'] == 'accept'),
        hasLength(1),
      );
      // Subsequent winner cancellation does not authorize this losing packet.
      await winner.reject(mismatch: false);
      await loser.check();
      expect(loser.view.endReason?.name, 'codeAlreadyUsed');
      expect(installed, 1);
    },
  );

  for (final persist in [false, true]) {
    test(
      'refusal native write interruption recovers atomically persisted=$persist',
      () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        SecureProtocolStore store(String id) => SecureProtocolStore(
          identity: const LocalDataIdentity.guest(),
          binding: id,
          requireCurrent: () {},
        );
        final remote = _Remote()..refusal = 'valid';
        final relay = TrustedAddAutoRelay(
          origin: Uri.parse(_v['ticket']['origin']),
          enabled: true,
          dio: Dio()..httpClientAdapter = remote,
          socketConnect: (_) async => _Ticket(remote),
        );
        addTearDown(relay.close);
        var clock = _v['now'] as int;
        TrustedAddAutoJoiner joiner() => TrustedAddAutoJoiner(
          local: store('gw-add-code-local'),
          storeFor: store,
          keysFor: (id) =>
              BindingKeys(store(id).related(ProtocolRecord.authority)),
          relay: relay,
          connect: (_, _) async => fail('loser has no Pair'),
          install: (_, _, _) async => fail('loser cannot install'),
          removeRevokedBinding: (_) async => fail('loser cannot remove'),
          now: () => clock,
          automatic: false,
        );
        final values = _RefusalAckLossValues(
          await const FlutterSecureStorage().readAll(),
          persist: persist,
        );
        FlutterSecureStorage.setMockInitialValues(values);
        final first = joiner();
        await first.submit(_v['code']);
        expect(values.interrupted, isTrue);
        expect(first.view.isTerminal, isFalse);
        expect(logs.join(), contains('event=add_auto.ticket.failed'));
        expect(logs.join(), contains('errorCode=local_store_failed'));
        final joining = (await store(
          'gw-add-code-local',
        ).readSnapshot())['r7Joining'];
        final op = (await store(
          joining['keyBinding'],
        ).readSnapshot())['addAuto'];
        expect(op['state'], persist ? 'refused' : 'selected');
        expect(op['ticketRefusal'] != null, persist);
        expect(op['fence'], persist ? 'pair_used' : null);
        expect(op['intent'], persist ? null : 1);
        expect(op['generation'], persist ? 2 : 1);
        expect(op['ticket'] == null, persist);
        expect(op['packet'] == null, persist);
        await first.close();
        if (persist) {
          remote.loseTicket = true;
          clock = (_v['ticket']['expires'] as int) + 600001;
        }
        final restored = joiner();
        addTearDown(restored.close);
        final reads = remote.ticketPackets.length;
        await restored.start();
        expect(restored.view.isTerminal, isTrue);
        expect(restored.view.endReason?.name, 'codeAlreadyUsed');
        expect(remote.ticketPackets.length, persist ? reads : reads + 1);
        expect(
          (await store(
            joining['keyBinding'],
          ).related(ProtocolRecord.authority).readRecord()).state,
          ProtocolRecordState.retired,
        );
      },
    );
  }

  for (final persist in [false, true]) {
    for (final archive in [false, true]) {
      test(
        'refusal key erasure resumes persisted=$persist archived=$archive',
        () async {
          final logs = <String>[];
          AppLogger.instance.installSessionSink(logs.add);
          addTearDown(AppLogger.instance.clearSessionSink);
          SecureProtocolStore store(String id) => SecureProtocolStore(
            identity: const LocalDataIdentity.guest(),
            binding: id,
            requireCurrent: () {},
          );
          final remote = _Remote()..refusal = 'valid';
          final relay = TrustedAddAutoRelay(
            origin: Uri.parse(_v['ticket']['origin']),
            enabled: true,
            dio: Dio()..httpClientAdapter = remote,
            socketConnect: (_) async => _Ticket(remote),
          );
          addTearDown(relay.close);
          TrustedAddAutoJoiner joiner() => TrustedAddAutoJoiner(
            local: store('gw-add-code-local'),
            storeFor: store,
            keysFor: (id) =>
                BindingKeys(store(id).related(ProtocolRecord.authority)),
            relay: relay,
            connect: (_, _) async => fail('loser has no Pair'),
            install: (_, _, _) async => fail('loser cannot install'),
            removeRevokedBinding: (_) async => fail('loser cannot remove'),
            now: () => _v['now'],
            automatic: false,
          );
          final values = _RefusalErasureLossValues(
            await const FlutterSecureStorage().readAll(),
            persist: persist,
          );
          FlutterSecureStorage.setMockInitialValues(values);
          final first = joiner();
          await first.submit(_v['code']);
          expect(values.interrupted, isTrue);
          expect(first.view.isTerminal, isTrue);
          expect(first.view.endReason?.name, 'codeAlreadyUsed');
          expect(logs.join(), contains('event=add_auto.cleanup.failed'));
          expect(logs.join(), contains('errorCode=local_store_failed'));
          final joining = (await store(
            'gw-add-code-local',
          ).readSnapshot())['r7Joining'];
          final provisional = store(joining['keyBinding']);
          expect(
            (await provisional
                .readSnapshot())['addAuto']['refusalErasurePending'],
            isTrue,
          );
          if (archive) {
            await first.newCode();
          } else {
            await first.close();
          }
          remote.loseTicket = true;
          final reads = remote.ticketPackets.length;
          final restored = joiner();
          addTearDown(restored.close);
          await restored.start();
          for (var n = 0; n < 100; n++) {
            if ((await provisional
                    .readSnapshot())['addAuto']['refusalErasurePending'] ==
                false) {
              break;
            }
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
          expect(
            (await provisional
                .readSnapshot())['addAuto']['refusalErasurePending'],
            isFalse,
          );
          expect(
            (await provisional.related(ProtocolRecord.authority).readRecord())
                .state,
            ProtocolRecordState.retired,
          );
          expect(
            restored.view.phase,
            archive ? AddCodePhase.entering : AddCodePhase.unavailable,
          );
          expect(remote.ticketPackets, hasLength(reads));
        },
      );
    }
  }

  for (final refusal in ['valid', 'key', 'group', 'packet', 'device', 'auth']) {
    test(
      'loser refusal $refusal is authenticated before terminal projection',
      () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        SecureProtocolStore store(String id) => SecureProtocolStore(
          identity: const LocalDataIdentity.guest(),
          binding: id,
          requireCurrent: () {},
        );
        final remote = _Remote()..refusal = refusal;
        final relay = TrustedAddAutoRelay(
          origin: Uri.parse(_v['ticket']['origin']),
          enabled: true,
          dio: Dio()..httpClientAdapter = remote,
          socketConnect: (_) async => _Ticket(remote),
        );
        addTearDown(relay.close);
        TrustedAddAutoJoiner joiner() => TrustedAddAutoJoiner(
          local: store('gw-add-code-local'),
          storeFor: store,
          keysFor: (id) =>
              BindingKeys(store(id).related(ProtocolRecord.authority)),
          relay: relay,
          connect: (_, _) async => fail('loser has no Pair'),
          install: (_, _, _) async => fail('loser cannot install'),
          removeRevokedBinding: (_) async => fail('loser cannot remove'),
          now: () => _v['now'],
          automatic: false,
        );
        final b = joiner();
        await b.submit(_v['code']);
        final valid = refusal == 'valid';
        expect(b.view.isTerminal, valid);
        expect(b.view.endReason?.name, valid ? 'codeAlreadyUsed' : null);
        expect(
          b.view.outcome,
          valid ? AddCodeOutcome.refused : AddCodeOutcome.pending,
        );
        expect(remote.sent, isEmpty);
        final joining = (await store(
          'gw-add-code-local',
        ).readSnapshot())['r7Joining'];
        final op = (await store(
          joining['keyBinding'],
        ).readSnapshot())['addAuto'];
        expect(op['state'], valid ? 'refused' : 'selected');
        expect(op['nonce'], isNull);
        if (valid) {
          expect(op['refusalErasurePending'], isFalse);
          expect(
            (await store(
              joining['keyBinding'],
            ).related(ProtocolRecord.authority).readRecord()).state,
            ProtocolRecordState.retired,
          );
        }
        expect(
          logs.join(),
          contains(
            valid ? 'phase=refusal_verified' : 'phase=refusal_unverified',
          ),
        );
        expect(logs.join(), isNot(contains(remote.device!['enc_key'])));
        await b.close();
        // A later winner cancellation cannot turn the consumed request into a
        // candidate. Restart must use durable evidence without another result read.
        remote.commit = false;
        remote.refusal = null;
        remote.loseTicket = true;
        if (valid) {
          final reads = remote.ticketPackets.length;
          logs.clear();
          final restored = joiner();
          await restored.start();
          await restored.check();
          expect(logs.join(), contains('phase=refusal_verified'));
          expect(logs.join(), contains('event=add_auto.ticket.blocked'));
          expect(logs.join(), contains('errorCode=pair_used'));
          expect(restored.view.isTerminal, isTrue);
          expect(restored.view.endReason?.name, 'codeAlreadyUsed');
          expect(remote.ticketPackets, hasLength(reads));
          await restored.close();
        }
      },
    );
  }
  for (final crashInstall in [false, true]) {
    for (final restart in [false, true]) {
      for (final rollback in [false, true]) {
        test(
          'selected r7 joiner reaches installed success without comparison, restart=$restart rollback=$rollback installCrash=$crashInstall',
          () async {
            final logs = <String>[];
            AppLogger.instance.installSessionSink(logs.add);
            addTearDown(AppLogger.instance.clearSessionSink);
            SecureProtocolStore store(String id) => SecureProtocolStore(
              identity: const LocalDataIdentity.guest(),
              binding: id,
              requireCurrent: () {},
            );
            BindingKeys keys(String id) =>
                BindingKeys(store(id).related(ProtocolRecord.authority));
            final remote = _Remote()
              ..loseChain = restart
              ..commit = !rollback;
            var relay = TrustedAddAutoRelay(
              origin: Uri.parse(_v['ticket']['origin']),
              enabled: true,
              dio: Dio()..httpClientAdapter = remote,
              socketConnect: (_) async => _Ticket(remote),
            );
            var installed = 0;
            final phases = <AddCodePhase>[];
            TrustedAddAutoJoiner joiner() => TrustedAddAutoJoiner(
              local: store('gw-add-code-local'),
              storeFor: store,
              keysFor: keys,
              relay: relay,
              connect: (qr, k) async => _Pair(remote),
              now: () => _v['now'],
              automatic: false,
              readProfile: () async =>
                  LocalDeviceProfile('Private test phone', 'android'),
              removeRevokedBinding: (_) async =>
                  fail('no installed binding to remove'),
              install: (state, provisional, url) async {
                await state.requireAddCodeAdmission(await state.readSnapshot());
                installed++;
                final source = await provisional.store.readSnapshot();
                await keys(
                  state.binding,
                ).store.transaction((s) async => s.addAll(source));
                if (crashInstall && installed == 1) {
                  throw StateError('synthetic_install_ack_lost');
                }
              },
            );
            var b = joiner();
            b.onChanged = () => phases.add(b.view.phase);
            await b.submit(_v['code']);
            if (restart) {
              expect(installed, 0);
              expect(b.view.phase, AddCodePhase.unknown);
              final saved = (await store(
                'gw-add-code-local',
              ).readSnapshot())['r7Joining'];
              final before = (await store(
                saved['keyBinding'],
              ).readSnapshot())['addAuto'];
              expect(before['nonce'], isNull);
              await b.close();
              remote.loseChain = false;
              b = joiner();
              b.onChanged = () => phases.add(b.view.phase);
              await b.start();
              expect(
                remote.sent
                    .where((p) => p['operation'] == 'chain_request')
                    .map((p) => canonicalString(p['body']))
                    .toSet(),
                hasLength(1),
              );
            }
            if (rollback) {
              expect(installed, 0);
              await b.close();
              relay.close();
              remote.commit = true;
              relay = TrustedAddAutoRelay(
                origin: Uri.parse(_v['ticket']['origin']),
                enabled: false,
                dio: Dio()..httpClientAdapter = remote,
                socketConnect: (_) async => _Ticket(remote),
              );
              b = joiner();
              b.onChanged = () => phases.add(b.view.phase);
              await b.start();
            }
            if (crashInstall) {
              expect(installed, 1);
              expect(b.view.phase, AddCodePhase.unknown);
              final pins = (await store(
                'gw-vector',
              ).readSnapshot())['listHash'];
              final native = await keys('gw-vector').publicDevice();
              await b.close();
              b = joiner();
              b.onChanged = () => phases.add(b.view.phase);
              await b.start();
              expect(
                (await store('gw-vector').readSnapshot())['listHash'],
                pins,
              );
              expect(await keys('gw-vector').publicDevice(), native);
              expect(logs.join(), contains('errorCode=local_store_failed'));
            }
            await Future<void>.delayed(Duration.zero);
            await b.check();
            expect(
              b.view.phase,
              AddCodePhase.added,
              reason: logs
                  .where(
                    (l) => l.contains('add_auto.') && l.contains('blocked'),
                  )
                  .join('\n'),
            );
            expect(installed, crashInstall ? 2 : 1);
            if (!restart && !rollback && !crashInstall) {
              final timeline = logs
                  .where(
                    (l) =>
                        l.contains('event=add_auto.install.progress') &&
                        l.contains('side=joiner'),
                  )
                  .toList();
              expect(
                timeline.map(
                  (l) => RegExp(r'phase=(\w+)').firstMatch(l)!.group(1),
                ),
                [
                  'discovery',
                  'chain',
                  'proof',
                  'approval',
                  'commit',
                  'ui_terminal',
                ],
              );
              expect(
                timeline
                    .map(
                      (l) =>
                          RegExp(r'operationId=(\d+)').firstMatch(l)!.group(1),
                    )
                    .toSet(),
                hasLength(1),
              );
              final times = timeline
                  .map(
                    (l) => int.parse(
                      RegExp(r'durationMs=(\d+)').firstMatch(l)!.group(1)!,
                    ),
                  )
                  .toList();
              expect(times.last, lessThanOrEqualTo(5000));
              for (var i = 1; i < times.length; i++) {
                expect(times[i], greaterThanOrEqualTo(times[i - 1]));
              }
            }
            expect(phases, isNot(contains(AddCodePhase.comparing)));
            expect((await store('gw-vector').readSnapshot())['mode'], 'e2e_v1');
            expect(
              remote.sent.where((p) => p['operation'] == 'accept'),
              hasLength(1),
            );
            expect(logs.join(), isNot(contains('Private test phone')));
            await b.close();
            relay.close();
          },
        );
      }
    }
  }
  test(
    'rejected history releases the submission budget before fresh entry',
    () async {
      SecureProtocolStore store(String id) => SecureProtocolStore(
        identity: const LocalDataIdentity.guest(),
        binding: id,
        requireCurrent: () {},
      );
      final remote = _Remote()..loseChain = true;
      final relay = TrustedAddAutoRelay(
        origin: Uri.parse(_v['ticket']['origin']),
        enabled: true,
        dio: Dio()..httpClientAdapter = remote,
        socketConnect: (_) async => _Ticket(remote),
      );
      final b = TrustedAddAutoJoiner(
        local: store('gw-add-code-local'),
        storeFor: store,
        keysFor: (id) =>
            BindingKeys(store(id).related(ProtocolRecord.authority)),
        relay: relay,
        connect: (qr, k) async => _Pair(remote),
        now: () => _v['now'],
        automatic: false,
        removeRevokedBinding: (_) async {},
        install: (_, _, _) async => fail('uncommitted'),
      );
      addTearDown(() async {
        await b.close();
        relay.close();
      });
      await b.submit(_v['code']);
      await b.reject(mismatch: false);
      await b.newCode();
      final local = await store('gw-add-code-local').readSnapshot();
      expect(local['r7Joining'], isNull);
      expect(local['r7RejectedJoins'], hasLength(1));
      expect(local['addCodeBudget']['active'], isNull);
      remote.evidenceGate = Completer<void>();
      final restored = TrustedAddAutoJoiner(
        local: store('gw-add-code-local'),
        storeFor: store,
        keysFor: (id) =>
            BindingKeys(store(id).related(ProtocolRecord.authority)),
        relay: relay,
        connect: (qr, k) async => _Pair(remote),
        now: () => _v['now'],
        automatic: false,
        removeRevokedBinding: (_) async {},
        install: (_, _, _) async => fail('rejected history cannot install'),
      );
      final entry = restored.start();
      try {
        await remote.evidenceEntered.future;
        expect(
          await Future.any([
            entry.then((_) => true),
            Future<bool>.delayed(
              const Duration(milliseconds: 100),
              () => false,
            ),
          ]),
          true,
          reason: 'rejected history must not block the foreground',
        );
        expect(restored.view.phase, AddCodePhase.entering);
      } finally {
        remote.evidenceGate!.complete();
        await entry;
        await restored.close();
      }
    },
  );
}

final class _RefusalErasureLossValues extends _ChainAckLossValues {
  _RefusalErasureLossValues(super.saved, {required super.persist});
  @override
  void operator []=(String key, String value) {
    if (!interrupted &&
        key.endsWith('.authority') &&
        jsonDecode(value)['retired'] == true) {
      interrupted = true;
      if (persist) saved[key] = value;
      throw StateError('synthetic_refusal_erasure_ack_lost');
    }
    saved[key] = value;
  }
}

final class _RefusalAckLossValues extends _ChainAckLossValues {
  _RefusalAckLossValues(super.saved, {required super.persist});
  @override
  void operator []=(String key, String value) {
    if (!interrupted &&
        key.endsWith('.state') &&
        jsonDecode(value)['addAuto']?['state'] == 'refused') {
      interrupted = true;
      if (persist) saved[key] = value;
      throw StateError('synthetic_refusal_ack_lost');
    }
    saved[key] = value;
  }
}

final class _ChainAckLossValues extends MapBase<String, String> {
  _ChainAckLossValues(this.saved, {required this.persist});
  final Map<String, String> saved;
  final bool persist;
  bool interrupted = false;
  @override
  String? operator [](Object? key) => saved[key];
  @override
  void operator []=(String key, String value) {
    if (!interrupted && key.endsWith('.state')) {
      final op = jsonDecode(value)['addAuto'];
      if (op?['chainComplete'] == true && op?['hello'] == null) {
        interrupted = true;
        if (persist) saved[key] = value;
        throw StateError('synthetic_chain_ack_lost');
      }
    }
    saved[key] = value;
  }

  @override
  Iterable<String> get keys => saved.keys;
  @override
  void clear() => saved.clear();
  @override
  String? remove(Object? key) => saved.remove(key);
}

class _NoLegacy extends Fake implements AddCodeActions {
  @override
  set onChanged(void Function() callback) {}
  @override
  AddCodeView get view => const AddCodeView(AddCodePhase.entering);
  @override
  Future<void> submit(String input) async =>
      fail('selected r7 cannot fall back');
  @override
  Future<void> close() async {}
}
