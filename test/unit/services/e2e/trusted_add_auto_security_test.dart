// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/e2e/protocol/trusted_add_auto.dart';
import 'package:unboundchat/services/e2e/protocol/trusted_add_code.dart';

void main() {
  final v = protocolMap(
    jsonDecode(
      File('protocol/vectors/trusted-add-auto-v1-r7.json').readAsStringSync(),
    ),
  );
  Map<String, dynamic> m(String key) =>
      protocolMap(jsonDecode(jsonEncode(v[key])));
  final now = v['now'] as int;
  final key = v['predecessor']['body']['connector']['sign_key'] as String;
  final ownerSeed = unhex(v['seeds']['owner']);
  final connectorSeed = unhex(v['seeds']['connector']);
  Matcher error(String code) =>
      throwsA(isA<FormatException>().having((e) => e.message, 'code', code));
  Future<Map<String, dynamic>> sign(
    String kind,
    Map<String, dynamic> body, {
    bool owner = false,
  }) =>
      TrustedAddAuto.signMessage(kind, body, owner ? ownerSeed : connectorSeed);
  Future<void> verifyResult(
    Map<String, dynamic> result, {
    List<Map<String, dynamic>>? chain,
  }) => TrustedAddAuto.verifyTicketResult(
    result,
    m('ticket'),
    m('ticket_request'),
    chain ?? [m('predecessor')],
    now,
  );
  Future<void> verifyCommit({
    Map<String, dynamic>? receipt,
    Map<String, dynamic>? plan,
    Map<String, dynamic>? start,
    Map<String, dynamic>? successor,
  }) => TrustedAddAuto.verifyCommit(
    receipt ?? m('receipt'),
    plan ?? m('plan'),
    start ?? m('start'),
    m('acceptance'),
    m('approval'),
    m('predecessor'),
    successor ?? m('successor'),
  );

  test(
    'creation, owner chain, delivered request and genuine sibling hashes',
    () async {
      await TrustedAddAuto.verifyCreation(
        m('creation'),
        m('predecessor'),
        v['requester'],
        now,
      );
      await TrustedAddAuto.verifyOffer(m('offer'), m('request'), m('ticket'), [
        m('predecessor'),
      ], now);
      await TrustedAddAuto.verifyGroupReady(
        m('ready'),
        m('request'),
        m('offer'),
        protocolMap(v['sibling']['offer']),
        now,
      );
      final ready = await sign('group-ready', {
        ...protocolMap(v['ready']['body']),
        'r6_offer_hash': '01' * 32,
      });
      await expectLater(
        TrustedAddAuto.verifyGroupReady(
          ready,
          m('request'),
          m('offer'),
          protocolMap(v['sibling']['offer']),
          now,
        ),
        error('scope_mismatch'),
      );
      await expectLater(
        TrustedAddAuto.verifyCreation(
          m('creation'),
          m('predecessor'),
          v['device']['id'],
          now,
        ),
        error('scope_mismatch'),
      );
    },
  );
  test(
    'delivered owner request is mandatory before hello even with valid bearer MAC',
    () async {
      final h = (v['hpke'] as List).firstWhere(
        (h) => h['id'] == 'ticket_result',
      );
      final ctx = TrustedAddAuto.ticketHpkeContext(
        'result',
        await TrustedAddAuto.hash(m('ticket')),
        protocolMap(h['header']),
      );
      final plain = await hpkeOpen(
        await HpkeRecipient.fromSeed(unhex(h['recipient_seed'])),
        unhex(h['packet']['enc']),
        ctx['info']!,
        ctx['aad']!,
        unhex(h['packet']['ciphertext']),
      );
      final length =
          (plain[0] << 24) | (plain[1] << 16) | (plain[2] << 8) | plain[3];
      final result = protocolMap(parseCanonical(plain.sublist(4, length + 4)));
      await verifyResult(result);
      final missing = Map<String, dynamic>.from(result['body'])
        ..remove('offer_request');
      await expectLater(
        verifyResult({...result, 'body': missing}),
        error('invalid_shape'),
      );
      final changed = await sign('offer-request', {
        ...protocolMap(result['body']['offer_request']['body']),
        'action_id': '00' * 16,
      }, owner: true);
      final body = {...protocolMap(result['body']), 'offer_request': changed};
      await expectLater(
        verifyResult({'body': body, 'mac': result['mac']}),
        error('invalid_proof'),
      );
      await expectLater(
        verifyResult({
          'body': body,
          'mac': await TrustedAddAuto.ticketResultMac(
            v['ticket']['ticket_key'],
            body,
          ),
        }),
        error('scope_mismatch'),
      );
      final forged = {
        ...protocolMap(result['body']['offer_request']),
        'signature': '00' * 64,
      };
      final offer = await sign('offer', {
        ...protocolMap(result['body']['offer']['body']),
        'request_hash': await TrustedAddAuto.hash(forged),
      });
      final forgedBody = {
        ...protocolMap(result['body']),
        'offer': offer,
        'offer_request': forged,
      };
      await expectLater(
        verifyResult({
          'body': forgedBody,
          'mac': await TrustedAddAuto.ticketResultMac(
            v['ticket']['ticket_key'],
            forgedBody,
          ),
        }),
        error('invalid_signature'),
      );
      await expectLater(
        verifyResult(result, chain: []),
        error('list_rollback'),
      );
    },
  );
  test(
    'original lifetime and exact expiry, peer skew and strict self clock',
    () {
      final window = {'issued': 1000000, 'expires': 1120000};
      TrustedAddAuto.lifetime(window, 940000);
      TrustedAddAuto.lifetime(window, 1119999, self: true);
      expect(
        () => TrustedAddAuto.lifetime(window, 939999),
        error('clock_skew'),
      );
      expect(
        () => TrustedAddAuto.lifetime(window, 999999, self: true),
        error('pair_expired'),
      );
      expect(
        () => TrustedAddAuto.lifetime(window, 1120000),
        error('pair_expired'),
      );
      expect(
        () => TrustedAddAuto.lifetime({...window, 'expires': 1120001}, 1000000),
        error('pair_expired'),
      );
    },
  );
  test(
    'both role proofs, exact reserved Device/nonce and signatures',
    () async {
      expect(
        await TrustedAddAuto.verifyPairProof(
          m('proof'),
          m('offer'),
          m('device'),
          v['device_nonce'],
          now,
        ),
        v['values']['transcript_hash'],
      );
      for (final field in [
        'group_id',
        'owner_key',
        'offer_hash',
        'device_nonce',
        'connector_nonce',
      ]) {
        final p = m('proof');
        p['transcript'][field] = '01' * (field == 'group_id' ? 16 : 32);
        await expectLater(
          TrustedAddAuto.verifyPairProof(
            p,
            m('offer'),
            m('device'),
            v['device_nonce'],
            now,
          ),
          throwsFormatException,
        );
      }
      final p = m('proof');
      await expectLater(
        TrustedAddAuto.verifyPairProof(
          {
            ...p,
            'device_proof': p['connector_proof'],
            'connector_proof': p['device_proof'],
          },
          m('offer'),
          m('device'),
          v['device_nonce'],
          now,
        ),
        error('invalid_proof'),
      );
      await expectLater(
        TrustedAddAuto.verifyPairProof(
          {...p, 'device_signature': p['connector_signature']},
          m('offer'),
          m('device'),
          v['device_nonce'],
          now,
        ),
        error('invalid_signature'),
      );
    },
  );
  test('mode-bound proofs and approvals cannot cross r6/r7', () async {
    for (final e in {
      'revision': 6,
      'confirmation': 'other',
      'capability': 'other',
    }.entries) {
      await expectLater(
        TrustedAddAuto.pairValues({
          ...m('transcript'),
          e.key: e.value,
        }, v['offer']['body']['invitation']['body']['qr']['secret']),
        error('unsupported_version'),
      );
    }
    final old = protocolMap(
      jsonDecode(
        File('protocol/vectors/trusted-add-code-v1.json').readAsStringSync(),
      ),
    );
    await expectLater(
      TrustedAddAuto.verifyPairProof(
        {...m('proof'), 'device_proof': old['values']['device_proof']},
        m('offer'),
        m('device'),
        v['device_nonce'],
        now,
      ),
      error('invalid_proof'),
    );
    await expectLater(
      TrustedAddAuto.verifyAuthorization(
        protocolMap(old['comparison']),
        m('approval'),
        m('offer'),
        m('transcript'),
        m('label'),
        now,
      ),
      throwsFormatException,
    );
    await expectLater(
      TrustedAddCode.verifyMessage(
        'approve',
        m('approval'),
        v['predecessor']['body']['owner_key'],
      ),
      throwsFormatException,
    );
  });
  test(
    'owner approval binds exact acceptance; connector cannot approve',
    () async {
      await TrustedAddAuto.verifyAuthorization(
        m('acceptance'),
        m('approval'),
        m('offer'),
        m('transcript'),
        m('label'),
        now,
      );
      for (final approval in [
        await sign('auto-approve', {
          ...protocolMap(v['approval']['body']),
          'acceptance_hash': '01' * 32,
        }, owner: true),
        await sign('auto-approve', protocolMap(v['approval']['body'])),
      ]) {
        await expectLater(
          TrustedAddAuto.verifyAuthorization(
            m('acceptance'),
            approval,
            m('offer'),
            m('transcript'),
            m('label'),
            now,
          ),
          throwsFormatException,
        );
      }
      await expectLater(
        TrustedAddAuto.verifyAuthorization(
          m('acceptance'),
          m('approval'),
          m('offer'),
          m('transcript'),
          m('label'),
          v['ticket']['expires'],
        ),
        error('pair_expired'),
      );
    },
  );
  test(
    'secret-free historical commit and terminal checks bind saved plan-start',
    () async {
      await verifyCommit();
      await verifyCommit();
      await TrustedAddAuto.verifyTerminal(m('terminal'), m('start'), key);
      final terminal = await sign('terminal-receipt', {
        ...protocolMap(v['terminal']['body']),
        'plans': [
          {
            'plan_id': v['start']['body']['plan_id'],
            'plan_start_hash': '00' * 32,
          },
        ],
      });
      await expectLater(
        TrustedAddAuto.verifyTerminal(terminal, m('start'), key),
        error('scope_mismatch'),
      );
      final plan = await sign('plan-binding', {
        ...protocolMap(v['plan']['body']),
        'list_hash': '01' * 32,
      });
      await expectLater(verifyCommit(plan: plan), error('scope_mismatch'));
      final start = await sign('plan-start', {
        ...protocolMap(v['start']['body']),
        'plan_id': '01' * 16,
      });
      await expectLater(verifyCommit(start: start), error('scope_mismatch'));
    },
  );
  test(
    'even an owner-signed successor cannot elevate the new endpoint',
    () async {
      final body = protocolMap(m('successor')['body']);
      (body['devices'] as List).singleWhere(
        (d) => d['id'] == v['device']['id'],
      )['admin'] = true;
      final signature = await Ed25519().sign([
        ...domain('device-list'),
        ...canonical({'body': body, 'signer': 'owner'}),
      ], keyPair: await Ed25519().newKeyPairFromSeed(ownerSeed));
      final successor = {
        'body': body,
        'signer': 'owner',
        'signature': hex(signature.bytes),
      };
      final plan = await sign('plan-binding', {
        ...protocolMap(v['plan']['body']),
        'list_hash': await TrustedAddAuto.hash(successor),
      });
      final receipt = await sign('commit-receipt', {
        ...protocolMap(v['receipt']['body']),
        'list_hash': await TrustedAddAuto.hash(successor),
        'plan_binding_hash': await TrustedAddAuto.hash(plan),
      });
      await expectLater(
        verifyCommit(receipt: receipt, plan: plan, successor: successor),
        error('scope_mismatch'),
      );
    },
  );
  test(
    'metadata cannot elevate B; label, authenticated A and commit time bind event',
    () async {
      await TrustedAddAuto.verifyEvent(
        m('event'),
        m('metadata'),
        m('label'),
        m('receipt'),
        v['requester'],
        v['ticket']['issued'],
        key,
      );
      for (final changes in [
        {'added_by': v['device']['id']},
        {'added_at': v['ticket']['expires']},
      ]) {
        final metadata = await sign('device-metadata', {
          ...protocolMap(v['metadata']['body']),
          ...changes,
        });
        await expectLater(
          TrustedAddAuto.verifyEvent(
            m('event'),
            metadata,
            m('label'),
            m('receipt'),
            v['requester'],
            v['ticket']['issued'],
            key,
          ),
          error('scope_mismatch'),
        );
      }
      for (final name in ['', ' x', 'x\n', 'x\x7f', 'x' * 65]) {
        expect(
          () => TrustedAddAuto.checkBody('device-label', {
            ...protocolMap(v['label']['body']),
            'name': name,
          }),
          error('invalid_shape'),
        );
      }
      expect(
        () => TrustedAddAuto.checkBody('device-label', {
          ...protocolMap(v['label']['body']),
          'device': {...m('device'), 'admin': true},
        }),
        error('invalid_shape'),
      );
    },
  );
  test(
    'pending/unavailable and r6 selection cannot become r7 committed evidence',
    () {
      final pending = protocolMap(
        (v['signatures'] as List).firstWhere(
          (s) =>
              s['kind'] == 'evidence-result' &&
              s['message']['body']['state'] == 'pending',
        )['message']['body'],
      );
      for (final changes in [
        {'receipt': v['receipt']},
        {'state': 'unavailable', 'missing_survivors': 1},
      ]) {
        expect(
          () => TrustedAddAuto.checkBody('evidence-result', {
            ...pending,
            ...changes,
          }),
          error('invalid_shape'),
        );
      }
      expect(
        () => TrustedAddAuto.checkBody('terminal-receipt', {
          ...protocolMap(v['terminal']['body']),
          'selected_revision': 6,
        }),
        error('invalid_shape'),
      );
      expect(
        () => TrustedAddAuto.checkBody('evidence-result', {
          ...protocolMap(v['evidence_result']['body']),
          'receipt': null,
        }),
        error('invalid_shape'),
      );
    },
  );
}
