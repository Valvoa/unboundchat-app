// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/e2e/protocol/mailbox_auth.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_mailbox.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late HttpServer server;
  late StreamSubscription<HttpRequest> subscription;
  late SimpleKeyPair pair;
  late WebSocket liveSocket;
  late String endpoint;
  late Map<String, dynamic> challenge;
  late List<String> logs;
  var phoneOffset = 0;
  var challengeAge = 0;
  String? rejection;
  String? rejectionReason;
  String? wrongOrigin;
  var closeOnly = false;
  var challengeLifetime = 60000;
  var sessionLifetime = 600000;
  var challengeOverrides = <String, dynamic>{};
  var bootstrap = false;
  var signed = false;
  int? refuseUpgrade;
  int? refusePiece;
  String? pieceRetryAfter;
  List<int>? pieceBody;
  var advertisesAccountProof = false;
  var redirectUpgrade = false;
  late Uri upgradeUri;
  late String? upgradeAuthorization;
  late String? proofOffer;
  late String? refusalOffer;
  Object? acknowledgesRefusal;
  late Map<String, dynamic> authFrame;

  setUpAll(() async {
    root = Directory('build').createTempSync('mailbox-auth-');
    final generated = await Process.run('openssl', [
      'req',
      '-new',
      '-x509',
      '-newkey',
      'rsa:2048',
      '-nodes',
      '-config',
      '/dev/null',
      '-keyout',
      '${root.path}/tls.key',
      '-out',
      '${root.path}/tls.crt',
      '-days',
      '1',
      '-subj',
      '/CN=mailbox-auth',
      '-addext',
      'subjectAltName=IP:127.0.0.1',
    ]);
    expect(generated.exitCode, 0);
    final context = SecurityContext()
      ..useCertificateChain('${root.path}/tls.crt')
      ..usePrivateKey('${root.path}/tls.key');
    SecurityContext.defaultContext.setTrustedCertificates(
      '${root.path}/tls.crt',
    );
    final overrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = overrides);
    server = await HttpServer.bindSecure(
      InternetAddress.loopbackIPv4,
      0,
      context,
    );
    pair = await Ed25519().newKeyPair();
    endpoint = '11' * 16;
    subscription = server.listen((request) async {
      if (request.uri.path.startsWith('/e2e/v1/blobs/')) {
        if (refusePiece case final status?) {
          request.response.statusCode = status;
          if (pieceRetryAfter case final hint?) {
            request.response.headers.set('retry-after', hint);
          }
          if (pieceBody case final body?) request.response.add(body);
          await request.response.close();
          return;
        }
        final encoded = request.headers
            .value('authorization')!
            .substring('UnboundBlob '.length);
        final proof = protocolMap(
          parseCanonical(base64Url.decode(base64Url.normalize(encoded))),
        );
        final body = protocolMap(proof['body']);
        final now = DateTime.now().millisecondsSinceEpoch;
        final valid =
            body['expires'] is int &&
            body['expires'] > now &&
            body['expires'] <= now + 60000 &&
            body['origin'] == 'https://127.0.0.1:${server.port}' &&
            await verifySignature(hex((await pair.extractPublicKey()).bytes), [
              ...domain('blob-auth'),
              ...canonical(body),
            ], proof['signature'] as String);
        request.response.statusCode = valid ? 200 : 403;
        if (valid) request.response.add(List.filled(65552, 42));
        await request.response.close();
        return;
      }
      if (redirectUpgrade &&
          !request.uri.queryParameters.containsKey('redirected')) {
        request.response.statusCode = HttpStatus.found;
        request.response.headers.set('location', '/e2e/v1?redirected=1');
        await request.response.close();
        return;
      }
      if (refuseUpgrade case final status?) {
        request.response.statusCode = status;
        request.response.write('PRIVATE-RELAY-REFUSAL');
        await request.response.close();
        return;
      }
      upgradeUri = request.uri;
      upgradeAuthorization = request.headers.value('authorization');
      proofOffer = request.headers.value('unbound-account-proof');
      refusalOffer = request.headers.value('unbound-publish-refusal');
      final socket = liveSocket = await WebSocketTransformer.upgrade(request);
      if (bootstrap) {
        socket.add(canonicalString({'type': 'error', 'code': 'pair_expired'}));
        socket.listen((_) => fail('bootstrap must not send transport auth'));
        return;
      }
      final now = DateTime.now().millisecondsSinceEpoch;
      challenge = {
        'v': 1,
        'origin': wrongOrigin ?? 'https://127.0.0.1:${server.port}',
        'binding': 'gw-auth',
        'endpoint': endpoint,
        'nonce': '22' * 32,
        'issued': now - challengeAge,
        'expires': now - challengeAge + challengeLifetime,
      };
      challenge.addAll(challengeOverrides);
      socket.add(
        canonicalString({
          'type': 'challenge',
          'body': challenge,
          if (advertisesAccountProof) 'account_proof': 1,
        }),
      );
      socket.listen((raw) async {
        final frame = authFrame = protocolMap(
          parseCanonical(protocolText(raw as String)),
        );
        signed = await verifySignature(
          hex((await pair.extractPublicKey()).bytes),
          [...domain('transport-auth'), ...canonical(challenge)],
          frame['signature'] as String,
        );
        if (rejection != null) {
          if (!closeOnly) {
            socket.add(canonicalString({'type': 'error', 'code': rejection}));
          }
          await socket.close(4401, rejectionReason ?? rejection);
        } else {
          socket.add(
            canonicalString({
              'type': 'authenticated',
              'session': '33' * 32,
              'expires':
                  DateTime.now().millisecondsSinceEpoch + sessionLifetime,
              'publish_refusal': ?acknowledgesRefusal,
            }),
          );
        }
      });
    });
  });
  tearDownAll(() async {
    await subscription.cancel();
    await server.close(force: true);
    pair.destroy();
    root.deleteSync(recursive: true);
  });
  setUp(() {
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    phoneOffset = 0;
    challengeAge = 0;
    rejection = null;
    rejectionReason = null;
    wrongOrigin = null;
    closeOnly = false;
    challengeLifetime = 60000;
    sessionLifetime = 600000;
    challengeOverrides = {};
    bootstrap = false;
    signed = false;
    refuseUpgrade = null;
    refusePiece = null;
    pieceRetryAfter = null;
    pieceBody = null;
    advertisesAccountProof = false;
    acknowledgesRefusal = null;
    redirectUpgrade = false;
  });

  Future<HermesE2eMailbox> connect({
    String? pairId,
    bool hostedPair = false,
    Future<String?> Function()? accountBearer,
    bool trusted = true,
    bool offerPublishRefusal = false,
    bool embedded = false,
  }) => HermesE2eMailbox.connect(
    url: 'wss://127.0.0.1:${server.port}/e2e/v1',
    binding: 'gw-auth',
    endpoint: endpoint,
    sign: (bytes) => Ed25519().sign(bytes, keyPair: pair),
    epoch: 1,
    routing: !embedded && (pairId == null || hostedPair)
        ? 'hosted'
        : 'embedded',
    pairId: pairId,
    accountBearer: accountBearer,
    offerPublishRefusal: offerPublishRefusal,
    accountRelayOriginForTesting: Uri.parse(
      trusted ? 'https://127.0.0.1:${server.port}' : 'https://relay.invalid',
    ),
    now: () => DateTime.now().millisecondsSinceEpoch + phoneOffset,
  );

  test('hosted account proof stays in the signed auth exchange', () async {
    const bearer = 'SYNTHETIC-MAILBOX-ACCOUNT-BEARER';
    advertisesAccountProof = true;
    final client = await connect(accountBearer: () async => bearer);
    await client.close();
    expect(proofOffer, '1');
    expect(authFrame['provider'], 'supabase');
    expect(authFrame['token'], bearer);
    expect(signed, isTrue);
    expect(upgradeUri.toString(), isNot(contains(bearer)));
    expect(upgradeAuthorization, isNull);

    rejection = bearer;
    rejectionReason = 'account_proof_required';
    closeOnly = true;
    try {
      await connect(accountBearer: () async => bearer);
      fail('expected account proof refusal');
    } on MailboxAuthException catch (error) {
      expect(error.reason, 'account_proof_required');
      e2eConnectDegraded('open_mailbox_auth', error, 'gw-auth');
    }
    expect(logs.join(), contains('reason=account_proof_required'));
    expect(logs.join(), isNot(contains(bearer)));
  });

  test(
    'a relay without account negotiation still gets key-only auth',
    () async {
      final client = await connect(
        accountBearer: () async {
          fail('an old relay must not read the bearer');
        },
      );
      await client.close();
      expect(authFrame['provider'], 'device-key');
      expect(authFrame['token'], isNull);
    },
  );

  test(
    'an untrusted TLS relay cannot read or negotiate an account bearer',
    () async {
      final client = await connect(
        trusted: false,
        accountBearer: () async {
          fail('an untrusted relay must not read the bearer');
        },
      );
      await client.close();
      expect(proofOffer, isNull);
      expect(authFrame['token'], isNull);
    },
  );

  test('named refusals need both the offer and the acknowledgement', () async {
    acknowledgesRefusal = 1;
    final negotiated = await connect(offerPublishRefusal: true);
    await negotiated.close();
    expect(refusalOffer, '1');
    expect(negotiated.publishRefusal, isTrue);

    // An older relay ignores the header and keeps the legacy frame.
    acknowledgesRefusal = null;
    final legacy = await connect(offerPublishRefusal: true);
    await legacy.close();
    expect(refusalOffer, '1');
    expect(legacy.publishRefusal, isFalse);

    // Without an offer the field is not part of the canonical frame.
    acknowledgesRefusal = 1;
    await expectLater(connect(), throwsFormatException);
    expect(refusalOffer, isNull);
    acknowledgesRefusal = 2;
    await expectLater(
      connect(offerPublishRefusal: true),
      throwsFormatException,
    );
  });

  test('a bootstrap or embedded socket never offers named refusals', () async {
    final embedded = await connect(
      pairId: null,
      hostedPair: false,
      embedded: true,
      offerPublishRefusal: true,
    );
    await embedded.close();
    expect(refusalOffer, isNull);
    expect(embedded.publishRefusal, isFalse);

    bootstrap = true;
    final pairing = await connect(
      pairId: '55' * 16,
      hostedPair: true,
      offerPublishRefusal: true,
    );
    await pairing.close();
    expect(refusalOffer, isNull);
    expect(pairing.publishRefusal, isFalse);
  });

  test('account negotiation refuses a redirected upgrade', () async {
    advertisesAccountProof = true;
    redirectUpgrade = true;
    try {
      await connect(
        accountBearer: () async {
          fail('a redirected socket must not read the bearer');
        },
      );
      fail('expected the upgrade redirect to fail');
    } on WebSocketException catch (error) {
      expect(error.httpStatusCode, HttpStatus.found);
      e2eConnectDegraded('open_mailbox', error, 'gw-auth');
    }
    expect(logs.join(), contains('event=api.hermes_connect.degraded'));
  });

  test('a signed-out hosted member sends only a key proof', () async {
    advertisesAccountProof = true;
    final client = await connect(accountBearer: () async => null);
    await client.close();
    expect(authFrame['provider'], 'device-key');
    expect(authFrame['token'], isNull);
  });

  test('a late upgrade is closed after the connection deadline', () async {
    final pending = Completer<WebSocket>();
    final socket = _FaultSocket();
    await expectLater(
      HermesE2eMailbox.ownConnection(
        pending.future,
        within: const Duration(milliseconds: 5),
      ),
      throwsA(isA<TimeoutException>()),
    );
    pending.complete(socket);
    await Future<void>.delayed(Duration.zero);
    expect(socket.closeCalls, 1);
    expect(logs.join(), contains('event=api.hermes_connect.timed_out'));
  });

  test('late socket close failures are diagnosed', () async {
    final pending = Completer<WebSocket>();
    final socket = _FaultSocket()..failClose = true;
    await expectLater(
      HermesE2eMailbox.ownConnection(
        pending.future,
        within: const Duration(milliseconds: 5),
      ),
      throwsA(isA<TimeoutException>()),
    );
    pending.complete(socket);
    await Future<void>.delayed(Duration.zero);
    expect(logs.join(), contains('operation=late_mailbox_close'));
    expect(logs.join(), contains('errorCode=operation_invalid_state'));
    expect(logs.join(), contains('errorType=StateError'));
    expect(logs.join(), isNot(contains('PRIVATE-CLOSE-FAILURE')));
  });

  test('an upgrade before the deadline remains owned by its caller', () async {
    final socket = _FaultSocket();
    expect(
      await HermesE2eMailbox.ownConnection(Future.value(socket)),
      same(socket),
    );
    expect(socket.closeCalls, 0);
    await socket.close();
  });

  test(
    'QR bootstrap errors retain their own frame and skip transport auth',
    () async {
      bootstrap = true;
      final client = await connect(pairId: '55' * 16);
      addTearDown(client.close);
      expect(await client.next(), {'type': 'error', 'code': 'pair_expired'});
      expect(signed, isFalse);
      expect(logs.join(), isNot(contains('hermes_mailbox_auth_rejected')));
    },
  );

  test('hosted QR bootstrap uses pair route without member auth', () async {
    bootstrap = true;
    final client = await connect(pairId: '55' * 16, hostedPair: true);
    addTearDown(client.close);
    expect(await client.next(), {'type': 'error', 'code': 'pair_expired'});
    expect(signed, isFalse);
  });

  Future<MailboxAuthException> failedConnection(String reason) async {
    Object? fault;
    try {
      final client = await connect();
      await client.close();
    } on Object catch (error) {
      fault = error;
      e2eConnectDegraded('open_mailbox_auth', error, 'gw-auth');
    }
    expect(fault, isA<MailboxAuthException>());
    final line = logs.singleWhere(
      (line) => line.contains('stage=open_mailbox_auth'),
    );
    expect(line, contains('errorCode=hermes_mailbox_auth_rejected'));
    expect(line, contains('reason=$reason'));
    expect(logs.join(), isNot(contains('PRIVATE-RELAY-CONTENT')));
    expect(logs.join(), isNot(contains('private-origin.invalid')));
    return fault! as MailboxAuthException;
  }

  for (final status in [401, 429]) {
    test('a relay that refuses the upgrade with $status is named', () async {
      refuseUpgrade = status;
      Object? fault;
      try {
        final client = await connect();
        await client.close();
      } on Object catch (error) {
        fault = error;
        e2eConnectDegraded('open_mailbox', error, 'gw-auth');
      }
      expect(
        fault,
        isA<WebSocketException>().having(
          (error) => error.httpStatusCode,
          'httpStatusCode',
          status,
        ),
      );
      final line = logs.singleWhere(
        (line) => line.contains('stage=open_mailbox'),
      );
      expect(line, contains('event=api.hermes_connect.degraded'));
      expect(line, contains('upgradeStatus=http_$status'));
      expect(line, contains('reason=relay_refused'));
      final all = logs.join();
      for (final canary in [
        'PRIVATE-RELAY-REFUSAL',
        'gw-auth',
        endpoint,
        '127.0.0.1',
        'wss:',
        '/e2e/v1',
      ]) {
        expect(all, isNot(contains(canary)));
      }
    });
  }

  for (final (error, upgradeStatus, reason) in [
    (
      const WebSocketException('wss://PRIVATE-URI/e2e/v1?binding=gw-auth'),
      'no_status',
      'local_unavailable',
    ),
    (
      const WebSocketException('wss://PRIVATE-URI/e2e/v1?binding=gw-auth', 101),
      'not_upgraded',
      'local_unavailable',
    ),
    (
      const WebSocketException('wss://PRIVATE-URI/e2e/v1?binding=gw-auth', 418),
      'other_4xx',
      'relay_refused',
    ),
    (
      const WebSocketException('wss://PRIVATE-URI/e2e/v1?binding=gw-auth', 502),
      'other_5xx',
      'relay_refused',
    ),
  ]) {
    test('an upgrade failure ${error.httpStatusCode} logs $upgradeStatus', () {
      e2eConnectDegraded('open_mailbox', error, 'gw-auth');
      final line = logs.singleWhere(
        (line) => line.contains('stage=open_mailbox'),
      );
      expect(line, contains('upgradeStatus=$upgradeStatus'));
      expect(line, contains('reason=$reason'));
      expect(logs.join(), isNot(contains('PRIVATE-URI')));
      expect(logs.join(), isNot(contains('gw-auth')));
    });
  }

  test('a non-upgrade error carries no upgrade status', () {
    e2eConnectDegraded(
      'open_mailbox',
      const SocketException('PRIVATE-URI'),
      'gw-auth',
    );
    final line = logs.singleWhere(
      (line) => line.contains('stage=open_mailbox'),
    );
    expect(line, isNot(contains('upgradeStatus=')));
    expect(line, contains('reason=local_unavailable'));
  });

  for (final wireCode in ['invalid_envelope', 'PRIVATE-RELAY-CONTENT']) {
    test('auth error frame keeps only safe relay code $wireCode', () async {
      rejection = wireCode;
      final reason = mailboxAuthReason(wireCode);
      await failedConnection(reason);
      expect(logs.join(), contains('relayCode=$reason'));
    });
  }
  for (final closeReason in ['signature_invalid', 'PRIVATE-RELAY-CONTENT']) {
    test('auth close keeps only safe close reason $closeReason', () async {
      rejection = 'unauthenticated';
      rejectionReason = closeReason;
      closeOnly = true;
      final fault = await failedConnection(mailboxAuthReason(closeReason));
      expect(fault.closeCode, 4401);
      expect(logs.join(), contains('closeCode=4401'));
    });
  }
  test('a wrong origin has a fixed log reason and never signs', () async {
    wrongOrigin = 'https://private-origin.invalid';
    await failedConnection('origin_mismatch');
    expect(signed, isFalse);
  });
  for (final (field, value, reason) in [
    ('binding', 'gw-other', 'binding_mismatch'),
    ('endpoint', 'aa' * 16, 'endpoint_mismatch'),
    ('v', 2, 'unsupported_version'),
  ]) {
    test('a wrong $field is blocked and logged', () async {
      challengeOverrides[field] = value;
      await failedConnection(reason);
      expect(signed, isFalse);
    });
  }

  test('a large clock gap is blocked and logs the gap', () async {
    phoneOffset = -120000;
    await failedConnection('challenge_clock_skew');
    expect(signed, isFalse);
    expect(logs.join(), contains('clockSkewMs='));
  });
  test('a zero-lifetime challenge is blocked and logged', () async {
    challengeLifetime = 0;
    await failedConnection('challenge_lifetime_invalid');
    expect(signed, isFalse);
  });
  test('an expired challenge is blocked and logged', () async {
    challengeAge = 1000;
    challengeLifetime = 500;
    await failedConnection('challenge_expired');
    expect(signed, isFalse);
  });
  for (final lifetime in [-120000, 720000]) {
    test('invalid session lifetime $lifetime is blocked and logged', () async {
      sessionLifetime = lifetime;
      await failedConnection('session_lifetime_invalid');
    });
  }

  test(
    'session auth accepts a clock gap after an aged valid challenge',
    () async {
      phoneOffset = -1000;
      challengeAge = 2000;
      final client = await connect();
      addTearDown(client.close);
      expect(signed, isTrue);
    },
  );

  test(
    'post-auth socket failure survives the following send and is logged',
    () async {
      final client = await connect();
      addTearDown(client.close);
      final failed = expectLater(
        client.next(),
        throwsA(isA<SocketException>()),
      );
      await liveSocket.close(WebSocketStatus.goingAway);
      await failed;
      expect(
        () => client.send({'type': 'lists', 'after_epoch': 0, 'limit': 1}),
        throwsA(isA<SocketException>()),
      );
      expect(logs.join(), isNot(contains('unauthenticated')));
      final line = logs.singleWhere(
        (line) => line.contains('operation=mailbox_send'),
      );
      expect(line, contains('errorCode=async_read_failed'));
      expect(line, contains('errorRuntimeType=SocketException'));
    },
  );

  test(
    'socket stream error is retained by send without logging socket prose',
    () async {
      final socket = _FaultSocket();
      final client = HermesE2eMailbox.fromSocket(
        socket,
        Uri.parse('https://127.0.0.1'),
        'gw-auth',
        endpoint,
        (bytes) => Ed25519().sign(bytes, keyPair: pair),
        1,
        () => DateTime.now().millisecondsSinceEpoch,
      );
      addTearDown(client.close);
      const failure = SocketException('PRIVATE-SOCKET-CONTENT');
      final waiting = expectLater(client.next(), throwsA(same(failure)));
      socket.controller.addError(failure);
      await waiting;
      expect(() => client.send({'type': 'lists'}), throwsA(same(failure)));
      final line = logs.singleWhere(
        (line) => line.contains('operation=mailbox_send'),
      );
      expect(line, contains('errorCode=async_read_failed'));
      expect(logs.join(), isNot(contains('PRIVATE-SOCKET-CONTENT')));
      expect(logs.join(), isNot(contains('unauthenticated')));
    },
  );

  test('intentional mailbox close cancels an in-flight frame wait', () async {
    final socket = _FaultSocket();
    final client = HermesE2eMailbox.fromSocket(
      socket,
      Uri.parse('https://127.0.0.1'),
      'gw-auth',
      endpoint,
      (bytes) => Ed25519().sign(bytes, keyPair: pair),
      1,
      () => DateTime.now().millisecondsSinceEpoch,
    );
    final waiting = expectLater(client.next(), throwsA(isA<Exception>()));
    await client.close();
    await waiting;
    expect(logs.where((line) => line.contains('ERROR')), isEmpty);
    expect(
      logs.join(),
      contains('event=performance.bounded_operation.cancelled'),
    );
    expect(logs.join(), contains('reason=owner_closed'));
  });

  for (final (hint, wait) in [
    ('7', const Duration(seconds: 7)),
    ('soon', null),
    (null, null),
  ]) {
    test('a 429 piece with Retry-After $hint is a typed wait that keeps '
        'the session', () async {
      final client = await connect();
      addTearDown(client.close);
      refusePiece = HttpStatus.tooManyRequests;
      pieceRetryAfter = hint;
      await expectLater(
        client.blob('GET', '44' * 16, 0),
        throwsA(
          isA<HermesBlobRateLimited>()
              .having((e) => e.retryAfter, 'retryAfter', wait)
              .having((e) => e.errorCode, 'errorCode', 'provider_rate_limited'),
        ),
      );
      refusePiece = null;
      expect((await client.blob('GET', '44' * 16, 0))!.length, 65552);
    });
  }

  test('a relay rate limit body keeps the 429 a typed wait', () async {
    final client = await connect();
    addTearDown(client.close);
    refusePiece = HttpStatus.tooManyRequests;
    pieceRetryAfter = '7';
    pieceBody = utf8.encode('{"error":"rate_limited"}');
    await expectLater(
      client.blob('GET', '44' * 16, 0),
      throwsA(
        isA<HermesBlobRateLimited>().having(
          (e) => e.retryAfter,
          'retryAfter',
          const Duration(seconds: 7),
        ),
      ),
    );
  });

  test(
    'a 429 for the session piece cap renews the session, not a wait',
    () async {
      final client = await connect();
      addTearDown(client.close);
      refusePiece = HttpStatus.tooManyRequests;
      pieceRetryAfter = '7';
      pieceBody = utf8.encode('{"error":"quota_exceeded"}');
      await expectLater(
        client.blob('GET', '44' * 16, 0),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('blob_transport_refused'),
          ),
        ),
      );
    },
  );

  test('a spaced session piece cap body still renews the session', () async {
    final client = await connect();
    addTearDown(client.close);
    refusePiece = HttpStatus.tooManyRequests;
    pieceRetryAfter = '7';
    pieceBody = utf8.encode('{"error": "quota_exceeded"}');
    await expectLater(
      client.blob('GET', '44' * 16, 0),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          contains('blob_transport_refused'),
        ),
      ),
    );
  });

  test('a rate limit with a nested quota detail keeps the reader and '
      'its wait', () async {
    final client = await connect();
    addTearDown(client.close);
    refusePiece = HttpStatus.tooManyRequests;
    pieceRetryAfter = '7';
    pieceBody = utf8.encode(
      '{"error":"rate_limited","detail":{"error":"quota_exceeded"}}',
    );
    await expectLater(
      client.blob('GET', '44' * 16, 0),
      throwsA(
        isA<HermesBlobRateLimited>().having(
          (e) => e.retryAfter,
          'retryAfter',
          const Duration(seconds: 7),
        ),
      ),
    );
    refusePiece = null;
    expect((await client.blob('GET', '44' * 16, 0))!.length, 65552);
  });

  test('a session piece cap body padded to exactly 1 KiB still renews the '
      'session', () async {
    final client = await connect();
    addTearDown(client.close);
    refusePiece = HttpStatus.tooManyRequests;
    pieceRetryAfter = '7';
    pieceBody = utf8.encode('{"error":"quota_exceeded"}'.padRight(1024));
    expect(pieceBody, hasLength(1024));
    await expectLater(
      client.blob('GET', '44' * 16, 0),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          contains('blob_transport_refused'),
        ),
      ),
    );
  });

  for (final (label, body) in [
    (
      'a 1025-byte padded quota body',
      utf8.encode('{"error":"quota_exceeded"}'.padRight(1025)),
    ),
    (
      'an array holding the quota object',
      utf8.encode('[{"error":"quota_exceeded"}]'),
    ),
    ('an unclosed quota object', utf8.encode('{"error":"quota_exceeded"')),
    (
      'a quota object with trailing text',
      utf8.encode('{"error":"quota_exceeded"}!'),
    ),
    ('a JSON null', utf8.encode('null')),
    ('an unrelated quota field', utf8.encode('{"other":"quota_exceeded"}')),
    ('a different-case quota value', utf8.encode('{"error":"QUOTA_EXCEEDED"}')),
    (
      'an invalid UTF-8 body',
      [...utf8.encode('{"error":"quota_exceeded"'), 0xff, 0x7d],
    ),
  ]) {
    test('$label is not the session piece cap and keeps the reader and its '
        'wait', () async {
      final client = await connect();
      addTearDown(client.close);
      refusePiece = HttpStatus.tooManyRequests;
      pieceRetryAfter = '7';
      pieceBody = body;
      await expectLater(
        client.blob('GET', '44' * 16, 0),
        throwsA(
          isA<HermesBlobRateLimited>().having(
            (e) => e.retryAfter,
            'retryAfter',
            const Duration(seconds: 7),
          ),
        ),
      );
      refusePiece = null;
      expect((await client.blob('GET', '44' * 16, 0))!.length, 65552);
    });
  }

  test('another refused piece stays a protocol failure', () async {
    final client = await connect();
    addTearDown(client.close);
    refusePiece = HttpStatus.serviceUnavailable;
    pieceRetryAfter = '7';
    await expectLater(
      client.blob('GET', '44' * 16, 0),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          contains('blob_transport_refused'),
        ),
      ),
    );
  });

  test('a phone clock correction after auth keeps blob proofs valid', () async {
    final client = await connect();
    addTearDown(client.close);
    phoneOffset = 3600000;
    expect((await client.blob('GET', '44' * 16, 0))!.length, 65552);
  });

  for (final offset in [-1000, 0, 1000]) {
    test(
      'real TLS mailbox auth succeeds with phone offset $offset ms',
      () async {
        phoneOffset = offset;
        final client = await connect();
        addTearDown(client.close);
        expect(signed, isTrue);
        expect((await client.blob('GET', '44' * 16, 0))!.length, 65552);
      },
    );
  }
}

class _FaultSocket extends Stream<dynamic> implements WebSocket {
  final controller = StreamController<dynamic>();
  int closeCalls = 0;
  bool failClose = false;
  @override
  StreamSubscription<dynamic> listen(
    void Function(dynamic)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => controller.stream.listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );
  @override
  Future<void> close([int? code, String? reason]) async {
    closeCalls++;
    if (failClose) throw StateError('PRIVATE-CLOSE-FAILURE');
    // An unlistened test socket has no reader to drain StreamController.close.
    if (!controller.isClosed) unawaited(controller.close());
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
