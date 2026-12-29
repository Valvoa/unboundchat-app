// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  BindingKeys keys(String binding) => BindingKeys(
    SecureProtocolStore(
      identity: const LocalDataIdentity.guest(),
      binding: binding,
      record: ProtocolRecord.authority,
      requireCurrent: () {},
    ),
  );
  test(
    'profiles never share endpoint keys and restart preserves one identity',
    () async {
      final a = keys('gw-a'), b = keys('gw-b');
      final first = await a.create(owner: true),
          other = await b.create(owner: true);
      expect(await keys('gw-a').publicDevice(), first);
      expect(first['sign_key'], isNot(other['sign_key']));
      expect(first['enc_key'], isNot(other['enc_key']));
      expect(await a.ownerPublicKey(), isNot(await b.ownerPublicKey()));
      final signature = await a.sign([1, 2, 3]);
      expect(
        await verifySignature(first['sign_key'], [
          1,
          2,
          3,
        ], hex(signature.bytes)),
        isTrue,
      );
      final recipient = await keys('gw-a').recipient();
      final sealed = await hpkeSeal(recipient.publicKey, [1], [2], [3]);
      expect(await hpkeOpen(recipient, sealed.enc, [1], [2], sealed.ct), [3]);
      await a.retire();
      await expectLater(
        hpkeOpen(recipient, sealed.enc, [1], [2], sealed.ct),
        throwsFormatException,
      );
      await expectLater(a.create(), throwsFormatException);
    },
  );
  test(
    'staged rotation survives restart and cancelled material cannot activate',
    () async {
      final a = keys('gw-a');
      await a.create();
      final p = await a.proposeRotation('11' * 16, 2, '22' * 32);
      expect(await keys('gw-a').proposeRotation('11' * 16, 2, '22' * 32), p);
      expect(p['body']['enc_key'], isNot((await a.publicDevice())['enc_key']));
      await expectLater(
        a.proposeRotation('33' * 16, 2, '22' * 32),
        throwsFormatException,
      );
      await a.cancelRotation('11' * 16);
      expect(await a.proposeRotation('33' * 16, 2, '22' * 32), isNot(p));
    },
  );
  test(
    'authority refresh and activation serialize behind a signed pin write',
    () async {
      final a = keys('gw-a'), connector = keys('gw-connector');
      final device = await a.create(owner: true, admin: true);
      final server = await connector.create();
      final state = a.store.related(ProtocolRecord.state);
      Future<Map<String, dynamic>> signed(Map<String, dynamic> body) async {
        final unsigned = {'body': body, 'signer': 'owner'};
        return {
          ...unsigned,
          'signature': hex(
            (await a.sign([
              ...domain('device-list'),
              ...canonical(unsigned),
            ], owner: true)).bytes,
          ),
        };
      }

      final first = await signed({
        'v': 1,
        'binding': 'gw-a',
        'epoch': 1,
        'previous': '00' * 32,
        'owner_key': await a.ownerPublicKey(),
        'connector': server,
        'devices': [device],
      });
      await state.transaction(
        (s) => pinDeviceList(s, first, first['body']['owner_key']),
      );
      final previous = hex(await sha256(canonical(first)));
      final proposal = await a.proposeRotation('11' * 16, 2, previous);
      final next = await signed({
        ...protocolMap(first['body']),
        'epoch': 2,
        'previous': previous,
        'connector': {...server, 'key_id': '22' * 16, 'enc_key': '33' * 32},
        'devices': [
          {
            ...device,
            'key_id': proposal['body']['key_id'],
            'enc_key': proposal['body']['enc_key'],
          },
        ],
      });
      final entered = Completer<void>(), release = Completer<void>();
      final pin = state.transaction((s) async {
        entered.complete();
        await release.future;
        await pinDeviceList(s, next, s['owner']);
      });
      await entered.future;
      final activation = keys('gw-a').activatePinned(state);
      expect(await keys('gw-a').publicDevice(), device);
      release.complete();
      await Future.wait([pin, activation]);
      expect(await a.publicDevice(), next['body']['devices'][0]);
      expect((await a.store.readSnapshot())['staged'], isNull);
    },
  );
}
