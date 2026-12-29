// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:cryptography/cryptography.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/e2e/desktop_stream/desktop_protocol.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_offer.dart';

Map<String, dynamic> fixture(String name) => protocolMap(
  jsonDecode(File('protocol/vectors/$name.json').readAsStringSync()),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final p = fixture('e2e-v1')['pairing'];
  final invite = fixture('trusted-add-v1')['positive'][0]['invitation'];
  final desktop = fixture('desktop-stream-v1');
  final issued = p['transcript']['issued'] as int;
  final qr = protocolMap(invite['body']['qr']);
  final checks = <String, Future<void> Function(int)>{
    'pairing transcript': (now) async {
      await pairing(protocolMap(p['transcript']), unhex(p['secret']), now);
    },
    'server-issued invitation': (now) async {
      await parseTrustedAddInvitation(canonical(invite), now);
    },
    'QR': (now) async {
      parsePairingQr(canonical(qr), now);
    },
    'desktop setup': (now) async {
      DesktopSetup.decode(
        canonical(desktop['setup']),
        DesktopContext.fromJson({
          ...protocolMap(desktop['context']),
          'now': now,
        }),
      );
    },
  };
  for (final entry in checks.entries) {
    final start = entry.key == 'pairing transcript'
        ? issued
        : entry.key == 'desktop setup'
        ? desktop['setup']['body']['issued'] as int
        : qr['issued'] as int;
    test(
      '${entry.key} accepts 800 ms and exactly 60 s future issuance',
      () async {
        await entry.value(start - 800);
        await entry.value(start - 60000);
      },
    );
    test(
      '${entry.key} diagnoses 61 s future issuance in exported logs',
      () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        Object? rejection;
        try {
          await entry.value(start - 61000);
        } on Object catch (error) {
          rejection = error;
          trustedAddEvent('offer_unknown', error: error);
          e2eConnectDegraded('gateway_serial', error, null);
        }
        expect(
          rejection,
          isA<FormatException>().having(
            (e) => e.message,
            'reason',
            'clock_skew',
          ),
        );
        expect(rejection, isA<LoggableError>());
        for (final line in logs) {
          expect(line, contains('reason=clock_skew'));
          expect(line, contains('clockSkewMs=61000'));
          expect(line, contains('errorCode=clock_skew'));
        }
        expect(logs, hasLength(2));
        expect(logs.join(), isNot(contains(qr['secret'] as String)));
      },
    );
    for (final skew in [-86400000, -300000, 300000, 86400000]) {
      test('${entry.key} independent app clock skew $skew', () async {
        final expires = entry.key == 'pairing transcript'
            ? p['transcript']['expires'] as int
            : entry.key == 'desktop setup'
            ? desktop['setup']['body']['expires'] as int
            : qr['expires'] as int;
        final now = start + skew;
        if (skew < -60000) {
          await expectLater(
            entry.value(now),
            throwsA(
              isA<FormatException>().having(
                (e) => e.message,
                'reason',
                'clock_skew',
              ),
            ),
          );
        } else if (now >= expires) {
          await expectLater(
            entry.value(now),
            throwsA(
              isA<FormatException>().having(
                (e) => e.message,
                'reason',
                entry.key == 'desktop setup'
                    ? 'stream_expired'
                    : 'pair_expired',
              ),
            ),
          );
        } else {
          await entry.value(now);
        }
        // An earlier wall time does not modify the issuer's signed deadline.
        await expectLater(
          entry.value(expires),
          throwsA(isA<FormatException>()),
        );
      });
    }
    test('${entry.key} still expires at the original deadline', () async {
      final expires = entry.key == 'pairing transcript'
          ? p['transcript']['expires'] as int
          : entry.key == 'desktop setup'
          ? desktop['setup']['body']['expires'] as int
          : qr['expires'] as int;
      await expectLater(
        entry.value(expires),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'reason',
            entry.key == 'desktop setup' ? 'stream_expired' : 'pair_expired',
          ),
        ),
      );
    });
  }
  test(
    'phone cipher accepts connector-issued times up to 60 seconds ahead',
    () async {
      final start = desktop['setup']['body']['issued'] as int;
      for (final skew in [1000, 30000, 60000]) {
        final context = DesktopContext.fromJson({
          ...protocolMap(desktop['context']),
          'now': start - skew,
        });
        final setup = DesktopSetup.decode(canonical(desktop['setup']), context);
        final cipher = await DesktopCipher.create(
          setup,
          unhex(desktop['seeds']['stream_key']),
        );
        try {
          final frame = protocolMap(
            parseCanonical(await cipher.seal([1], () => context)),
          );
          expect(frame['header']['sequence'], 1);
          final incoming = (desktop['frames'] as List).firstWhere(
            (item) =>
                item['frame']['header']['direction'] == 'connector_to_phone',
          );
          expect(
            hex(await cipher.open(canonical(incoming['frame']), () => context)),
            incoming['plain'],
          );
        } finally {
          cipher.destroy();
        }
      }
    },
  );
  test('invalid and oversized QR windows remain pair_expired', () {
    for (final end in [qr['issued'], (qr['issued'] as int) + 600001]) {
      expect(
        () => parsePairingQr(
          canonical({...qr, 'expires': end}),
          qr['issued'] as int,
        ),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'reason',
            'pair_expired',
          ),
        ),
      );
    }
  });
  test(
    'Legacy cancellation opens a sealed offer without retaining its secret',
    () async {
      FlutterSecureStorage.setMockInitialValues({});
      final f = fixture('e2e-v1');
      final list = protocolMap(f['list']);
      final device = list['body']['devices'][0];
      SecureProtocolStore store(ProtocolRecord record) => SecureProtocolStore(
        identity: const LocalDataIdentity.guest(),
        binding: 'gw-vector',
        record: record,
        requireCurrent: () {},
      );
      final authority = store(ProtocolRecord.authority);
      await authority.transaction((s) async {
        s.addAll({
          'signing': base64Encode(unhex(f['keys']['devices'][0]['sign_seed'])),
          'encryption': base64Encode(
            unhex(f['keys']['devices'][0]['enc_seed']),
          ),
          'endpoint': device['id'],
          'keyId': device['key_id'],
          'admin': device['admin'],
        });
      });
      final keys = BindingKeys(authority), state = store(ProtocolRecord.state);
      final action = 'ab' * 16;
      await state.transaction((s) async {
        await pinDeviceList(s, list, list['body']['owner_key']);
        s['mailbox'] = {'url': 'wss://mailbox.example/e2e/v1'};
        s['deviceAdd'] = {'actionId': action, 'state': 'cancel_pending'};
      });
      final protocol = ProtocolClient(
        store: state,
        keys: keys,
        endpoint: device['id'],
        recipientKey: await keys.recipient(),
        sign: keys.sign,
        validatePayload: (_, _) {},
      );
      final signing = await Ed25519().newKeyPairFromSeed(
        unhex(f['keys']['connector_sign_seed']),
      );
      final invitation = protocolMap(jsonDecode(jsonEncode(invite)));
      final body = protocolMap(invitation['body']);
      final sample = DateTime.now().millisecondsSinceEpoch;
      body['qr']['url'] = 'wss://mailbox.example/e2e/v1';
      // This boundary samples wall time internally. Keep the real crypto path
      // safely inside the tolerance even on a loaded host; unit cases pin 800 ms.
      body['qr']['issued'] = sample + 30000;
      body['qr']['expires'] = sample + 630000;
      invitation['signature'] = hex(
        (await Ed25519().sign([
          ...utf8.encode('UnboundChat/trusted_add_v1/invitation\x00'),
          ...canonical(body),
        ], keyPair: signing)).bytes,
      );
      final envelope = await buildEnvelope(
        {
          ...protocolMap(f['envelopes'][1]['envelope']['header']),
          'epoch': 1,
          'seq': 1,
          'notify_class': 'silent',
          'bucket': 8192,
          'recipients': [
            {'id': device['id'], 'key_id': device['key_id']},
          ],
        },
        {'kind': 'pair', 'operation': 'offer', 'body': invitation},
        {
          'body': {
            ...protocolMap(list['body']),
            'epoch': 1,
            'devices': [device],
          },
        },
        (bytes) => Ed25519().sign(bytes, keyPair: signing),
      );
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final result = await openHermesE2eOffer(
        {'type': 'pair', 'pair_id': qr['pair_id'], 'envelope': envelope},
        protocol,
        action,
      );
      expect(
        DateTime.now().millisecondsSinceEpoch,
        lessThan(sample + 30000),
        reason:
            'The test must consume the offer while issued is still in the future',
      );
      expect(result, invitation);
      final saved = await state.readSnapshot();
      expect(saved['deviceAdd']['state'], 'cancel_pending');
      expect(saved['deviceAdd']['invitation'], isNull);
      expect(jsonEncode(saved), isNot(contains(qr['secret'])));
      expect(logs.join(), contains('state=cancel_offer_reconciled'));
      await sweepTrustedAddSecrets(state, committed: true);
    },
  );
}
