// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/e2e/application/add_code_controller.dart';
import 'package:unboundchat/features/e2e/application/devices_controller.dart';
import 'package:unboundchat/services/e2e/add_code_deadline.dart';
import 'package:unboundchat/services/e2e/add_code_owner.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/e2e/protocol/trusted_add_code.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final vectors = protocolMap(
    jsonDecode(
      File('protocol/vectors/trusted-add-code-v1.json').readAsStringSync(),
    ),
  );
  late SecureProtocolStore store;
  late List<String> logs;
  late AddCodeOwner owner;

  SecureProtocolStore storage(ProtocolRecord record) => SecureProtocolStore(
    identity: const LocalDataIdentity.guest(),
    binding: 'gw-vector',
    record: record,
    requireCurrent: () {},
  );

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    AddCodeDeadline.invalidateAll();
    store = storage(ProtocolRecord.state);
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
  });
  tearDown(() async {
    await owner.close();
    AddCodeDeadline.invalidateAll();
    AppLogger.instance.clearSessionSink();
  });

  Future<String> sign(List<int> payload, {String role = 'connector'}) async {
    final pair = await Ed25519().newKeyPairFromSeed(
      unhex(vectors['seeds'][role]),
    );
    try {
      return hex((await Ed25519().sign(payload, keyPair: pair)).bytes);
    } finally {
      pair.destroy();
    }
  }

  Future<_OfferPort> start(
    String invitationUrl, {
    String mailboxUrl = 'wss://mailbox.example/e2e/v1',
    bool resign = true,
  }) async {
    final offer = protocolMap(parseCanonical(canonical(vectors['offer'])));
    final actionId = resign
        ? hex(randomBytes(16))
        : offer['body']['offer_action_id'] as String;
    offer['body']['offer_action_id'] = actionId;
    final invitation = protocolMap(offer['body']['invitation']);
    invitation['body']['qr']['url'] = invitationUrl;
    if (resign) {
      // Sign even malformed URLs: the owner, rather than a fixture's producer,
      // must enforce the URL rules on a cryptographically authentic response.
      invitation['signature'] = await sign([
        ...utf8.encode('UnboundChat/trusted_add_v1/invitation\x00'),
        ...canonical(invitation['body']),
      ]);
      offer['signature'] = await sign([
        ...TrustedAddCode.domainBytes('offer'),
        ...canonical(offer['body']),
      ]);
    }
    final request = protocolMap(
      parseCanonical(
        canonical(
          (vectors['signatures'] as List).firstWhere(
            (entry) => entry['kind'] == 'offer-request',
          )['message'],
        ),
      ),
    );
    request['body']['clientActionId'] = actionId;
    request['signature'] = await sign([
      ...TrustedAddCode.domainBytes('offer-request'),
      ...canonical(request['body']),
    ], role: 'owner');
    await store.transaction((s) async {
      await pinDeviceList(
        s,
        protocolMap(vectors['predecessor']),
        vectors['predecessor']['body']['owner_key'],
      );
      s['mailbox'] = {'url': mailboxUrl, 'routing': 'hosted'};
      s['addCodeOwner'] = {
        'request': {
          'request': request['body'],
          'owner_signature': request['signature'],
        },
        'code': vectors['code']['canonical'],
        'predecessor': s['list'],
        'state': 'requesting',
        'statusReads': 0,
      };
      s['addCodeCreation'] = {
        'id': request['body']['clientActionId'],
        'attempts': 1,
      };
    });
    AddCodeDeadline.create(
      request['body']['clientActionId'],
      vectors['now'],
      vectors['ticket']['expires'],
      () => vectors['now'],
    );
    final port = _OfferPort(offer, protocolMap(vectors['ticket']));
    owner = AddCodeOwner(
      store: store,
      keys: BindingKeys(storage(ProtocolRecord.authority)),
      journal: storage(ProtocolRecord.addCodeRejection),
      port: port,
      origin: 'https://mailbox.example',
      now: () => vectors['now'],
      automatic: false,
    );
    await owner.start();
    return port;
  }

  Future<void> refused(_OfferPort port, String reason) async {
    expect(owner.view.phase, AddCodePhase.unavailable);
    expect(owner.view.code, isEmpty);
    expect(port.publications, 0);
    expect(port.statusReads, 0);
    final saved = (await store.readSnapshot())['addCodeOwner'];
    expect(saved['offer'], isNull);
    expect(saved['ticket'], isNull);
    expect(saved['record'], isNull);
    expect(
      logs,
      contains(
        allOf(
          contains('event=api.add_code.degraded'),
          contains('operation=offer'),
          contains('state=unavailable'),
          contains('errorRuntimeType=FormatException'),
          contains('reason=$reason'),
          contains('errorCode=e2e_code_unavailable'),
        ),
      ),
    );
    expect(logs.join(), isNot(contains(saved['code'])));
    expect(
      logs.join(),
      isNot(
        contains(port.offerMessage['body']['invitation']['body']['qr']['url']),
      ),
    );
  }

  test('signed HTTPS port zero cannot alias the pinned WSS port 443', () async {
    final port = await start('https://mailbox.example:0/e2e/v1');
    await refused(port, 'scope_mismatch');
  });

  test('a pinned WSS port zero cannot become the implicit TLS port', () async {
    final port = await start(
      'https://mailbox.example/e2e/v1',
      mailboxUrl: 'wss://mailbox.example:0/e2e/v1',
    );
    await refused(port, 'scope_mismatch');
  });

  test('matching out-of-range ports are rejected before comparison', () async {
    await refused(
      await start(
        'https://mailbox.example:65536/e2e/v1',
        mailboxUrl: 'wss://mailbox.example:65536/e2e/v1',
      ),
      'scope_mismatch',
    );
  });

  for (final (description, url, reason) in [
    ('HTTP', 'http://mailbox.example/e2e/v1', 'invalid_shape'),
    ('WS', 'ws://mailbox.example/e2e/v1', 'invalid_shape'),
    ('another host', 'https://other.example/e2e/v1', 'scope_mismatch'),
    ('another port', 'https://mailbox.example:8443/e2e/v1', 'scope_mismatch'),
    (
      'out-of-range port',
      'https://mailbox.example:65536/e2e/v1',
      'scope_mismatch',
    ),
    ('WSS port zero', 'wss://mailbox.example:0/e2e/v1', 'invalid_shape'),
    (
      'explicit HTTPS 443',
      'https://mailbox.example:443/e2e/v1',
      'invalid_shape',
    ),
    ('explicit WSS 443', 'wss://mailbox.example:443/e2e/v1', 'invalid_shape'),
    ('uppercase host', 'https://MAILBOX.example/e2e/v1', 'invalid_shape'),
    ('trailing host dot', 'https://mailbox.example./e2e/v1', 'scope_mismatch'),
    (
      'userinfo',
      'https://user:password@mailbox.example/e2e/v1',
      'invalid_shape',
    ),
    ('dot segment', 'https://mailbox.example/e2e/./v1', 'invalid_shape'),
    ('parent segment', 'https://mailbox.example/a/../e2e/v1', 'invalid_shape'),
    (
      'encoded dot segment',
      'https://mailbox.example/a/%2E%2E/e2e/v1',
      'invalid_shape',
    ),
    ('encoded slash', 'https://mailbox.example/e2e%2Fv1', 'scope_mismatch'),
    ('encoded backslash', 'https://mailbox.example/e2e%5Cv1', 'scope_mismatch'),
    (
      'encoded unreserved character',
      'https://mailbox.example/e2e/%76%31',
      'invalid_shape',
    ),
    ('another path', 'https://mailbox.example/e2e/other', 'scope_mismatch'),
    (
      'trailing path slash',
      'https://mailbox.example/e2e/v1/',
      'scope_mismatch',
    ),
    ('query', 'https://mailbox.example/e2e/v1?x=1', 'invalid_shape'),
    ('empty query', 'https://mailbox.example/e2e/v1?', 'invalid_shape'),
    ('fragment', 'https://mailbox.example/e2e/v1#x', 'invalid_shape'),
    ('empty fragment', 'https://mailbox.example/e2e/v1#', 'invalid_shape'),
  ]) {
    test('owner refuses a signed invitation with $description', () async {
      await refused(await start(url), reason);
    });
  }

  test(
    'Unicode IDN cannot substitute for the serialized punycode host',
    () async {
      await refused(
        await start(
          'https://bücher.example/e2e/v1',
          mailboxUrl: 'wss://xn--bcher-kva.example/e2e/v1',
        ),
        'invalid_shape',
      );
    },
  );

  for (final (description, mailboxUrl) in [
    ('HTTP', 'http://mailbox.example/e2e/v1'),
    ('WS', 'ws://mailbox.example/e2e/v1'),
    ('HTTPS port zero', 'https://mailbox.example:0/e2e/v1'),
    ('out-of-range port', 'wss://mailbox.example:65536/e2e/v1'),
    ('userinfo', 'wss://user@mailbox.example/e2e/v1'),
    ('empty userinfo', 'wss://@mailbox.example/e2e/v1'),
    ('dot segment', 'wss://mailbox.example/e2e/./v1'),
    ('parent segment', 'wss://mailbox.example/a/../e2e/v1'),
    ('encoded dot segment', 'wss://mailbox.example/a/%2E%2E/e2e/v1'),
    ('encoded slash', 'wss://mailbox.example/e2e%2Fv1'),
    ('encoded backslash', 'wss://mailbox.example/e2e%5Cv1'),
    ('encoded unreserved character', 'wss://mailbox.example/e2e/%76%31'),
    ('query', 'wss://mailbox.example/e2e/v1?x=1'),
    ('fragment', 'wss://mailbox.example/e2e/v1#x'),
  ]) {
    test('owner also rejects $description in the saved pin', () async {
      await refused(
        await start('https://mailbox.example/e2e/v1', mailboxUrl: mailboxUrl),
        'scope_mismatch',
      );
    });
  }

  test('a Unicode saved host cannot alias a punycode invitation', () async {
    await refused(
      await start(
        'https://xn--bcher-kva.example/e2e/v1',
        mailboxUrl: 'wss://bücher.example/e2e/v1',
      ),
      'scope_mismatch',
    );
  });

  for (final (invitationUrl, mailboxUrl) in [
    ('https://mailbox.example/e2e/v1', 'wss://mailbox.example/e2e/v1'),
    ('wss://mailbox.example/e2e/v1', 'https://mailbox.example/e2e/v1'),
    ('https://mailbox.example/e2e/v1', 'wss://mailbox.example:443/e2e/v1'),
    ('wss://mailbox.example/e2e/v1', 'https://mailbox.example:443/e2e/v1'),
    ('https://mailbox.example/e2e/v1', 'wss://MAILBOX.EXAMPLE/e2e/v1'),
    (
      'https://mailbox.example:8443/e2e/v1',
      'wss://mailbox.example:8443/e2e/v1',
    ),
    (
      'wss://mailbox.example:8443/e2e/v1',
      'https://mailbox.example:8443/e2e/v1',
    ),
    ('https://mailbox.example:1/e2e/v1', 'wss://mailbox.example:1/e2e/v1'),
    (
      'https://mailbox.example:65535/e2e/v1',
      'wss://mailbox.example:65535/e2e/v1',
    ),
    (
      'https://xn--bcher-kva.example/e2e/v1',
      'wss://xn--bcher-kva.example/e2e/v1',
    ),
    ('https://mailbox.example./e2e/v1', 'wss://mailbox.example./e2e/v1'),
  ]) {
    test('owner accepts $invitationUrl pinned as $mailboxUrl', () async {
      final port = await start(invitationUrl, mailboxUrl: mailboxUrl);
      expect(owner.view.phase, AddCodePhase.showingCode);
      expect(owner.view.code, vectors['code']['display']);
      expect(port.publications, 1);
      expect(port.statusReads, 1);
      final saved = (await store.readSnapshot())['addCodeOwner'];
      expect(saved['offer'], port.offerMessage);
      expect(
        saved['offer']['body']['invitation']['body']['qr']['url'],
        invitationUrl,
      );
      expect(logs.join(), isNot(contains('event=api.add_code.degraded')));
    });
  }

  test(
    'canonical equivalence cannot excuse URL tampering without re-signing',
    () async {
      // The vector uses WSS. HTTPS compares equal only after authentication;
      // changing this field must still invalidate the invitation signature.
      await refused(
        await start('https://mailbox.example/e2e/v1', resign: false),
        'invalid_signature',
      );
    },
  );
}

final class _OfferPort implements AddCodeOwnerPort {
  _OfferPort(this.offerMessage, this.ticket);
  final Map<String, dynamic> offerMessage, ticket;
  int publications = 0, statusReads = 0;

  @override
  Future<E2eAddAuthority> authority() async => E2eAddAuthority.allowed;

  @override
  Future<Map<String, dynamic>> offer(Map<String, dynamic> request) async => {
    'offer': offerMessage,
    'ticket': ticket,
  };

  @override
  Future<Map<String, dynamic>> frame(Map<String, dynamic> frame) async {
    expect(frame['type'], 'add_code_put');
    publications++;
    return {
      'type': 'add_code_stored',
      'locator': frame['record']['header']['locator'],
      'record_hash': await TrustedAddCode.hash(frame['record']),
    };
  }

  @override
  Future<Map<String, dynamic>> request(
    String operation,
    Map<String, dynamic> body,
  ) async {
    expect(operation, 'trusted_add_status');
    statusReads++;
    return {'pair_id': body['pair_id'], 'offer_hash': body['offer_hash']};
  }

  @override
  Future<E2eDeviceChange> continueMembership(
    String pairId,
    Map<String, dynamic> device,
    Future<void> Function() authorize,
  ) async => throw StateError('URL validation cannot continue membership');
}
