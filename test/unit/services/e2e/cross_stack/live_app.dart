// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/async/bounded.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/features/e2e/application/protocol_pairing_actions.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_pairing_exchange.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_mailbox.dart';
import 'package:unboundchat/services/logging/log_events.dart';

Future<T> deadline<T>(Future<T> future) => bounded(
  future,
  within: const Duration(seconds: 25),
  onTimeout: LogEvents.performanceBoundedOperationFailed,
);

String freshId() => hex(randomBytes(16));
String uuid() {
  final value = freshId();
  return '${value.substring(0, 8)}-${value.substring(8, 12)}-4${value.substring(13, 16)}-a${value.substring(17, 20)}-${value.substring(20)}';
}

/// File-backed stand-in for the native secure-storage method channel. The real
/// ProtocolClient and SecureProtocolStore still own all admission transactions.
void installFileStorage(
  String root, {
  bool separateRecords = false,
  void Function(String key, String value)? onWrite,
}) {
  const channel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(channel, (call) async {
        final args = Map<String, dynamic>.from(call.arguments as Map);
        // Native secure storage addresses each key independently. A shared
        // JSON file adds quadratic fixture I/O when bindings run concurrently.
        final suffix = separateRecords
            ? hex(await sha256(utf8.encode(args['key'] as String)))
            : null;
        final file = File(
          suffix == null
              ? '$root/app-protected.json'
              : '$root/protected-$suffix.json',
        );
        final values = file.existsSync()
            ? Map<String, String>.from(
                jsonDecode(file.readAsStringSync()) as Map,
              )
            : <String, String>{};
        if (call.method == 'read') return values[args['key']];
        if (call.method == 'write') {
          values[args['key'] as String] = args['value'] as String;
          final temporary = File('${file.path}.new');
          temporary.writeAsStringSync(jsonEncode(values), flush: true);
          temporary.renameSync(file.path);
          onWrite?.call(args['key'] as String, args['value'] as String);
          return null;
        }
        throw StateError('unsupported_secure_storage_operation');
      });
}

final class LiveApp {
  LiveApp(this.inputs, {this.identity = const LocalDataIdentity.guest()}) {
    final context = SecurityContext(withTrustedRoots: false)
      ..setTrustedCertificates('${inputs['root']}/tls.crt');
    http = HttpClient(context: context)
      ..connectionTimeout = const Duration(seconds: 5);
  }
  final Map<String, dynamic> inputs;
  final LocalDataIdentity identity;
  late final HttpClient http;
  late SecureProtocolStore store;
  late ProtocolClient client;
  late BindingKeys keys;
  late HpkeRecipient recipient;
  late Map<String, dynamic> device, list, qr;
  Map<String, dynamic>? scope;
  WebSocket? socket;
  StreamIterator<dynamic>? frames;
  String session = '';
  int expires = 0;
  final messages = <Map<String, dynamic>>[];

  Future<Signature> sign(List<int> bytes) => keys.sign(bytes);
  Future<Signature> ownerSign(List<int> bytes) => keys.sign(bytes, owner: true);

  Future<List<int>> requestBytes(
    String url, {
    String method = 'GET',
    List<int>? body,
    Map<String, String> headers = const {},
  }) async {
    final uri = Uri.parse(url);
    if (uri.host != '127.0.0.1') throw StateError('external_request_refused');
    final request = await deadline(http.openUrl(method, uri));
    request.followRedirects = false;
    headers.forEach(request.headers.set);
    if (body != null) request.add(body);
    final response = await deadline(request.close());
    if (response.statusCode < 200 || response.statusCode >= 300) {
      final data = await response.fold<List<int>>(
        [],
        (all, bytes) => all..addAll(bytes),
      );
      String code = 'unknown';
      try {
        final value = jsonDecode(utf8.decode(data));
        final candidate = value['code'] ?? value['error'];
        if (candidate is String &&
            RegExp(r'^[a-z_]{1,64}$').hasMatch(candidate)) {
          code = candidate;
        }
      } on FormatException {
        code = 'invalid_response';
      }
      throw StateError('local_http_refused_${response.statusCode}_$code');
    }
    return deadline(
      response.fold<List<int>>([], (all, bytes) => all..addAll(bytes)),
    );
  }

  Future<Map<String, dynamic>> json(
    String url, [
    Map<String, dynamic>? body,
  ]) async => protocolMap(
    jsonDecode(
      utf8.decode(
        await requestBytes(
          url,
          method: body == null ? 'GET' : 'POST',
          body: body == null ? null : canonical(body),
        ),
      ),
    ),
  );
  Future<Map<String, dynamic>> control(
    String path, [
    Map<String, dynamic>? body,
  ]) => json('${inputs['control']}$path', body);

  Future<void> pair({
    bool featureActions = false,
    Map<String, dynamic>? invitation,
  }) async {
    qr = invitation == null
        ? await control('/qr')
        : protocolMap(invitation['body']['qr']);
    File(
      '${inputs['root']}/qr-private-${qr['pair_id']}.json',
    ).writeAsStringSync(jsonEncode(qr), flush: true);
    keys = BindingKeys(
      SecureProtocolStore(
        identity: identity,
        binding: qr['binding'] as String,
        record: ProtocolRecord.authority,
        requireCurrent: () {},
      ),
    );
    device = await keys.create(
      owner: invitation == null,
      admin: invitation == null || invitation['body']['admin'] == true,
    );
    recipient = await keys.recipient();
    store = SecureProtocolStore(
      identity: identity,
      binding: qr['binding'] as String,
      requireCurrent: () {},
    );
    final ownerPublic = invitation == null
        ? (await keys.ownerPublicKey())!
        : invitation['body']['owner_key'] as String;
    final pairing = PairingSession(
      store: store,
      sign: sign,
      now: () => DateTime.now().millisecondsSinceEpoch,
    );
    final wire = PairingWire(
      qr: qr,
      device: device,
      owner: ownerPublic,
      store: store,
      recipient: recipient,
      sign: sign,
    );
    Future<void> send(String operation, Map<String, dynamic> body) async {
      final bytes = await wire.seal(
        operation,
        body,
        DateTime.now().millisecondsSinceEpoch,
      );
      expect(utf8.decode(bytes).contains(qr['secret'] as String), isFalse);
      await requestBytes(
        '${inputs['relay']}/__harness/pair',
        method: 'POST',
        body: bytes,
      );
    }

    final seen = <String>{};
    Future<Map<String, dynamic>> nextSealed() => deadline(() async {
      for (;;) {
        final batch = await json(
          '${inputs['relay']}/__harness/pair?pair=${qr['pair_id']}&endpoint=${device['id']}',
        );
        for (final frame in batch['frames']) {
          if (seen.add(frame['envelope']['header']['id'] as String)) {
            return protocolMap(frame);
          }
        }
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }());
    if (featureActions) {
      final exchange = HermesE2ePairingExchange(
        wire: wire,
        mailbox: _PairSpool(
          sendFrame: (frame) async {
            final bytes = canonical(frame);
            expect(
              utf8.decode(bytes).contains(qr['secret'] as String),
              isFalse,
            );
            await requestBytes(
              '${inputs['relay']}/__harness/pair',
              method: 'POST',
              body: bytes,
            );
          },
          nextFrame: nextSealed,
        ),
      );
      final actions = ProtocolPairingActions(
        authorityForBinding: (_) async => PairingAuthority(
          session: pairing,
          device: device,
          ownerKey: ownerPublic,
          exchange: exchange,
          ownerSign: invitation == null ? ownerSign : null,
          prepareTrustedAdd: exchange.prepareTrustedAdd,
        ),
      );
      final compared = await actions.start(
        canonicalString(invitation ?? qr),
        store.binding,
      );
      await control('/confirm', {'id': qr['pair_id'], 'sas': compared.sas});
      await actions.confirm();
      list = protocolMap((await store.readSnapshot())['list']);
      client = makeClient();
      return;
    }
    Future<Map<String, dynamic>> next() async =>
        wire.open(canonical(await nextSealed()));
    await pairing.begin(canonical(qr), device, ownerPublic);
    await send('hello', await pairing.hello());
    final challenge = await next();
    final comparison = await pairing.challenge(protocolMap(challenge['body']));
    await send('proof', protocolMap(comparison['proof']));
    await send('confirm', await pairing.confirm());
    await control('/confirm', {'id': qr['pair_id'], 'sas': comparison['sas']});
    final candidate = await next();
    final commit = await pairing.signGenesisCandidate(
      protocolMap(candidate['body']),
      ownerSign,
    );
    await send('commit', commit);
    list = protocolMap((await next())['body']);
    await pairing.acceptResult(list);
    client = makeClient();
  }

  ProtocolClient makeClient() => ProtocolClient(
    store: store,
    endpoint: device['id'] as String,
    keys: keys,
    recipientKey: recipient,
    sign: sign,
    validatePayload: (payload, sender) {
      exact(payload, [
        'kind',
        'operation',
        'request_id',
        'scope',
        'body',
        'preview',
      ]);
      if (payload['kind'] != 'app_v3' || payload['body'] is! Map) {
        protocolFail('invalid_shape');
      }
    },
  );

  Future<void> connect({String? attack}) async {
    await disconnect();
    socket = await deadline(
      WebSocket.connect(
        qr['url'] as String,
        customClient: http,
        headers: {
          'unbound-route': base64Url
              .encode(
                canonical({'binding': qr['binding'], 'endpoint': device['id']}),
              )
              .replaceAll('=', ''),
          'x-harness-attack': ?attack,
        },
      ),
    );
    frames = StreamIterator(socket!);
    final challenge = await nextFrame();
    expect(challenge['type'], 'challenge');
    final body = protocolMap(challenge['body']);
    expect(body['origin'], inputs['relay']);
    expect(body['binding'], qr['binding']);
    expect(body['endpoint'], device['id']);
    final now = DateTime.now().millisecondsSinceEpoch;
    expect(body['issued'] <= now && now < body['expires'], isTrue);
    socket!.add(
      canonicalString({
        'type': 'auth',
        'provider': 'device-key',
        'challenge': body,
        'token': null,
        'signature': hex(
          (await sign([...domain('transport-auth'), ...canonical(body)])).bytes,
        ),
      }),
    );
    final auth = await nextFrame();
    expect(auth['type'], 'authenticated');
    session = auth['session'] as String;
    expires = auth['expires'] as int;
  }

  Future<Map<String, dynamic>> nextFrame() async {
    if (!await deadline(frames!.moveNext())) {
      throw StateError('mailbox_closed_unknown');
    }
    return protocolMap(parseCanonical(utf8.encode(frames!.current as String)));
  }

  Future<Map<String, dynamic>> rpc(Map<String, dynamic> frame) async {
    socket!.add(canonicalString(frame));
    return nextFrame();
  }

  Future<int> get through => store.transaction(
    (state) async =>
        state['streams']?[list['body']['connector']['id']]?['through']
            as int? ??
        0,
  );
  Future<Map<String, dynamic>> snapshot() => store.transaction(
    (state) async => protocolMap(jsonDecode(jsonEncode(state))),
  );
  Future<void> restore(Map<String, dynamic> state) =>
      store.transaction((current) async {
        current.clear();
        current.addAll(protocolMap(jsonDecode(jsonEncode(state))));
      });

  Future<List<dynamic>> fetchRaw({int? after}) async {
    final batch = await rpc({
      'type': 'fetch',
      'epoch': list['body']['epoch'],
      'sender': list['body']['connector']['id'],
      'after': after ?? await through,
      'limit': 100,
    });
    expect(batch['type'], 'batch');
    return batch['envelopes'] as List;
  }

  Future<void> fetch() async {
    for (final envelope in await fetchRaw()) {
      final payload = await client.receive(canonical(envelope));
      if (payload == null || payload['kind'] == 'delivery_ack') continue;
      if (payload['operation'] == 'device_scope' &&
          payload['body']['endpoint'] == device['id']) {
        scope = protocolMap(payload['body']['scope']);
      }
      messages.add(payload);
    }
  }

  Future<Map<String, dynamic>> wait(
    bool Function(Map<String, dynamic>) predicate,
  ) => deadline(() async {
    for (;;) {
      final matches = messages.where(predicate);
      if (matches.isNotEmpty) return matches.first;
      await fetch();
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }());

  Future<Map<String, dynamic>> send(
    String operation,
    Map<String, dynamic> body,
  ) async {
    final requestId = freshId();
    final bytes = await client.queue({
      'kind': 'app_v3',
      'operation': operation,
      'request_id': requestId,
      'scope': scope,
      'body': body,
      'preview': null,
    }, now: DateTime.now().millisecondsSinceEpoch);
    final result = await rpc({
      'type': 'publish',
      'envelope': parseCanonical(bytes),
    });
    expect(result['type'], 'stored');
    return {'request_id': requestId, 'wire': bytes};
  }

  Future<Map<String, dynamic>> action(Map<String, dynamic> body) async {
    final sent = await send('actions', body);
    return wait((m) => m['request_id'] == sent['request_id']);
  }

  Future<int> acknowledge() async {
    final ack = protocolMap((await snapshot())['pendingAck']);
    final bytes = await client.queue(
      ack,
      now: DateTime.now().millisecondsSinceEpoch,
    );
    expect(
      (await rpc({
        'type': 'publish',
        'envelope': parseCanonical(bytes),
      }))['type'],
      'stored',
    );
    return ack['through'] as int;
  }

  Future<List<int>> blob(
    String method,
    Map<String, dynamic> manifest, {
    List<int>? sealed,
  }) async {
    final body = {
      'v': 1,
      'session': session,
      'origin': inputs['relay'],
      'binding': qr['binding'],
      'endpoint': device['id'],
      'epoch': list['body']['epoch'],
      'method': method,
      'file_id': manifest['file_id'],
      'index': 0,
      'digest': sealed == null ? '00' * 32 : hex(await sha256(sealed)),
      'nonce': hex(randomBytes(32)),
      'expires': [
        expires,
        DateTime.now().millisecondsSinceEpoch + 50000,
      ].reduce((a, b) => a < b ? a : b),
    };
    final proof = {
      'body': body,
      'signature': hex(
        (await sign([...domain('blob-auth'), ...canonical(body)])).bytes,
      ),
    };
    return requestBytes(
      '${inputs['relay']}/e2e/v1/blobs/${qr['binding']}/${manifest['file_id']}/0',
      method: method,
      body: sealed,
      headers: {
        'authorization':
            'UnboundBlob ${base64Url.encode(canonical(proof)).replaceAll('=', '')}',
      },
    );
  }

  Future<void> disconnect() async {
    await frames?.cancel();
    await socket?.close();
    frames = null;
    socket = null;
  }

  Future<void> close() async {
    await disconnect();
    http.close(force: true);
  }
}

/// Only the harness bootstrap spool is adapted. Production pairing actions,
/// the sealed exchange, key authority and admission all run unchanged.
final class _PairSpool implements HermesMailboxSession {
  _PairSpool({required this.sendFrame, required this.nextFrame});
  final Future<void> Function(Map<String, dynamic>) sendFrame;
  final Future<Map<String, dynamic>> Function() nextFrame;
  Future<void> _tail = Future.value();
  @override
  void send(Map<String, dynamic> frame) {
    _tail = _tail.then((_) => sendFrame(frame));
  }

  @override
  Future<Map<String, dynamic>> next() async {
    await _tail;
    return nextFrame();
  }

  @override
  Future<void> close() => _tail;
  @override
  Future<void> publish(List<int> envelope) async =>
      throw StateError('Not a stream mailbox');
  @override
  Future<List<int>?> blob(
    String method,
    String file,
    int index, {
    List<int>? sealed,
  }) async => throw StateError('Not a media mailbox');
}

/// The hosted harness has a separate opaque Pair spool. Only this bootstrap
/// adapter joins that spool to the real mailbox; app offer checks stay intact.
final class PairOfferMailbox implements HermesMailboxSession {
  PairOfferMailbox(this.delegate, this.app, this.endpoint, this.seen);
  final HermesMailboxSession delegate;
  final LiveApp app;
  final String endpoint;
  final Set<String> seen;
  bool _fetch = false;
  @override
  void send(Map<String, dynamic> frame) {
    _fetch = frame['type'] == 'fetch';
    delegate.send(frame);
  }

  @override
  Future<Map<String, dynamic>> next() async {
    if (_fetch) {
      _fetch = false;
      final response = await app.control('/offer-frame?endpoint=$endpoint');
      if (response['frame'] != null) {
        final frame = protocolMap(response['frame']);
        if (seen.add(frame['envelope']['header']['id'] as String)) return frame;
      }
    }
    return delegate.next();
  }

  @override
  Future<void> publish(List<int> bytes) => delegate.publish(bytes);
  @override
  Future<List<int>?> blob(
    String method,
    String file,
    int index, {
    List<int>? sealed,
  }) => delegate.blob(method, file, index, sealed: sealed);
  @override
  Future<void> close() => delegate.close();
}
