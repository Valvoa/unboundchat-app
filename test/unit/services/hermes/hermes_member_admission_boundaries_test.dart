// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/e2e/protocol/mailbox_auth.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_mailbox.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_pairing_exchange.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_runtime.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/storage/secure_storage_read_cache.dart';

import '../../../helpers/hermes_runtime_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const bearer = 'SYNTHETIC-MEMBER-ADMISSION-SECRET';
  late HttpServer relay;
  late Uri origin;
  late String mailboxUrl;
  late List<String> logs;
  late List<Map<String, dynamic>> received;
  late bool refuse;

  setUpAll(() async {
    final directory = Directory('build').createTempSync('hermes-member-auth-');
    addTearDown(() => directory.deleteSync(recursive: true));
    final key = '${directory.path}/key.pem';
    final certificate = '${directory.path}/cert.pem';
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
      key,
      '-out',
      certificate,
      '-days',
      '1',
      '-subj',
      '/CN=hermes-member-auth',
      '-addext',
      'subjectAltName=IP:127.0.0.1',
    ]);
    expect(generated.exitCode, 0);
    final serverContext = SecurityContext()
      ..useCertificateChain(certificate)
      ..usePrivateKey(key);
    SecurityContext.defaultContext.setTrustedCertificates(certificate);
    final overrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = overrides);
    relay = await HttpServer.bindSecure(
      InternetAddress.loopbackIPv4,
      0,
      serverContext,
    );
    addTearDown(() => relay.close(force: true));
    origin = Uri.parse('https://127.0.0.1:${relay.port}');
    mailboxUrl = 'wss://127.0.0.1:${relay.port}/e2e/v1';
    relay.listen((request) async {
      final socket = await WebSocketTransformer.upgrade(request);
      final now = DateTime.now().millisecondsSinceEpoch;
      socket.add(
        canonicalString({
          'type': 'challenge',
          'body': {
            'v': 1,
            'origin': origin.toString(),
            'binding': request.uri.queryParameters['binding'],
            'endpoint': request.uri.queryParameters['endpoint'],
            'nonce': hex(randomBytes(32)),
            'issued': now,
            'expires': now + 60000,
          },
          'account_proof': 1,
        }),
      );
      await for (final raw in socket) {
        final frame = protocolMap(parseCanonical(protocolText(raw as String)));
        received.add(frame);
        if (refuse) {
          await socket.close(4401, 'account_proof_required');
          break;
        }
        socket.add(
          canonicalString({
            'type': 'authenticated',
            'session': '33' * 32,
            'expires': now + 600000,
          }),
        );
      }
    });
  });
  setUp(() {
    SecureStorageReadCache.clearAll();
    FlutterSecureStorage.setMockInitialValues({});
    logs = [];
    received = [];
    refuse = true;
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
  });

  final refused = isA<MailboxAuthException>().having(
    (error) => error.reason,
    'sanitized reason',
    'account_proof_required',
  );

  for (final sourceFails in [false, true]) {
    final reason = sourceFails ? 'account_rejected' : 'account_proof_required';
    test(
      'ordinary runtime reports hosted member auth reason $reason',
      () async {
        final identity = LocalDataIdentity.authenticated('fixture-account');
        final fixture = await runtimeTestFixture(identity: identity);
        final runtime = HermesE2eRuntime(
          identity: identity,
          repository: fixture.runtime.repository,
          requireCurrent: () {},
          connect:
              ({
                required url,
                required binding,
                required endpoint,
                required sign,
                required epoch,
                required routing,
                pairId,
                now,
              }) => HermesE2eMailbox.connect(
                url: url,
                binding: binding,
                endpoint: endpoint,
                sign: sign,
                epoch: epoch,
                routing: routing,
                pairId: pairId,
                now: now,
                accountBearer: () async {
                  if (sourceFails) throw StateError(bearer);
                  return bearer;
                },
                accountRelayOriginForTesting: origin,
              ),
        );
        addTearDown(() async {
          await runtime.close();
          await fixture.runtime.close();
          await fixture.db.close();
        });
        await runtime.start({
          'gw-vector': {'url': mailboxUrl, 'routing': 'hosted'},
        });
        await expectLater(
          runtime.gateway('gw-vector'),
          throwsA(
            isA<MailboxAuthException>().having(
              (error) => error.reason,
              'sanitized reason',
              reason,
            ),
          ),
        );
        if (sourceFails) {
          expect(received, isEmpty);
        } else {
          expect(received, isNotEmpty);
          expect(received.last, containsPair('provider', 'supabase'));
          expect(received.last, containsPair('token', bearer));
        }
        expect(
          logs,
          contains(
            allOf(
              contains('event=api.hermes_connect.degraded'),
              contains('stage=open_mailbox_auth'),
              contains('reason=$reason'),
            ),
          ),
        );
        expect(logs.join(), isNot(contains(bearer)));
      },
    );
  }

  test(
    'invite completion reports member proof refusal and retries admission',
    () async {
      final vector = protocolMap(
        jsonDecode(
          File('test/fixtures/protocol/e2e-v1.json').readAsStringSync(),
        ),
      );
      final pairing = protocolMap(vector['pairing']);
      final transcript = protocolMap(pairing['transcript']);
      final device = {...protocolMap(transcript['device']), 'admin': false};
      final qr = {...transcript}
        ..remove('owner_key')
        ..remove('device')
        ..remove('device_nonce')
        ..remove('connector_nonce');
      qr['secret'] = pairing['secret'];
      final int now = pairing['now'];
      final signing = await Ed25519().newKeyPairFromSeed(
        unhex(vector['keys']['devices'][0]['sign_seed']),
      );
      final connector = await Ed25519().newKeyPairFromSeed(
        unhex(vector['keys']['connector_sign_seed']),
      );
      addTearDown(signing.destroy);
      addTearDown(connector.destroy);
      Future<Signature> sign(List<int> bytes) =>
          Ed25519().sign(bytes, keyPair: signing);
      final store = SecureProtocolStore(
        identity: LocalDataIdentity.authenticated('fixture-account'),
        binding: 'gw-vector',
        requireCurrent: () {},
      );
      await PairingSession(store: store, sign: sign, now: () => now).begin(
        canonical(qr),
        device,
        transcript['owner_key'],
        deviceNonce: transcript['device_nonce'],
      );
      final result = {'receipt': 'fixture'};
      final packet = await buildEnvelope(
        {
          'v': 1,
          'mode': 'e2e_v1',
          'binding': 'gw-vector',
          'epoch': 1,
          'sender': transcript['connector_id'],
          'seq': 1,
          'id': hex(randomBytes(16)),
          'time': now,
          'notify_class': 'silent',
          'bucket': 1024,
          'nonce': hex(randomBytes(12)),
          'recipients': [
            {'id': device['id'], 'key_id': device['key_id']},
          ],
        },
        {'kind': 'pair', 'operation': 'result', 'body': result},
        {
          'body': {
            ...protocolMap(vector['list']['body']),
            'devices': [device],
          },
        },
        (bytes) => Ed25519().sign(bytes, keyPair: connector),
      );
      final bootstrap =
          _InviteMailbox(
              ProtocolClient(
                store: store,
                endpoint: transcript['connector_id'],
                recipientKey: await HpkeRecipient.fromSeed(
                  unhex(vector['keys']['connector_enc_seed']),
                ),
                sign: (bytes) => Ed25519().sign(bytes, keyPair: connector),
                validatePayload: (_, _) {},
              ),
            )
            ..frames.add({
              'type': 'pair',
              'pair_id': qr['pair_id'],
              'envelope': packet,
            });
      final exchange = HermesE2ePairingExchange(
        mailbox: bootstrap,
        now: () => now,
        wire: PairingWire(
          qr: qr,
          device: device,
          owner: transcript['owner_key'],
          store: store,
          recipient: await HpkeRecipient.fromSeed(
            unhex(vector['keys']['devices'][0]['enc_seed']),
          ),
          sign: sign,
        ),
        admitMember: () async {
          final connection = await HermesE2eMailbox.connect(
            url: mailboxUrl,
            binding: 'gw-vector',
            endpoint: device['id'],
            sign: sign,
            epoch: 1,
            routing: 'hosted',
            accountBearer: () async => bearer,
            accountRelayOriginForTesting: origin,
          );
          await connection.close();
        },
      );
      addTearDown(exchange.close);
      Future<Map<String, dynamic>> confirm() => exchange.confirm(
        {},
        (_) async => throw StateError('unexpected candidate'),
      );
      await expectLater(confirm(), throwsA(refused));
      expect(
        logs,
        contains(
          allOf(
            contains('event=api.hermes_pair_reconciliation.degraded'),
            contains('reason=account_proof_required'),
          ),
        ),
      );
      refuse = false;
      expect(await confirm(), result);
      expect(bootstrap.mailboxOperations, ['pair']);
      expect(received.map((frame) => frame['token']), [bearer, bearer]);
      expect(logs.join(), isNot(contains(bearer)));
    },
  );
}

final class _InviteMailbox extends RuntimeTestMailbox {
  _InviteMailbox(super.connector);

  @override
  void send(Map<String, dynamic> frame) {
    mailboxOperations.add(frame['type'] as String);
  }
}
