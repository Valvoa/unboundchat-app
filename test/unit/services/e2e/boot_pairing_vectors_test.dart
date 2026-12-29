// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/e2e/domain/boot_pairing_protocol.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';

void main() {
  final v =
      jsonDecode(
            File('protocol/vectors/boot-pairing-v1.json').readAsStringSync(),
          )
          as Map<String, dynamic>;
  test(
    'boot pairing uses the exact TypeScript transcript and role proofs',
    () async {
      final p = protocolMap(v['commit']);
      expect(
        await bootProofs(
          protocolMap(p['transcript']),
          unhex(v['secret']),
          v['now'],
        ),
        v['proofs'],
      );
      await verifyBootCommit(p, unhex(v['secret']), v['now']);
      await verifyDeviceList(
        protocolMap(p['list']),
        p['transcript']['setup']['owner_key'],
      );
      expect(p['list']['body'], bootListBody(protocolMap(p['transcript'])));
    },
  );
  test('manual setup admits only its operation-bound route and server', () {
    final t = protocolMap(jsonDecode(jsonEncode(v['commit']['transcript'])));
    final s = protocolMap(t['setup']);
    s['provider'] = 'manual';
    s['binding'] = 'gw-byoc-${s['operation_id']}';
    t['server_id'] = 'manual-${s['operation_id']}';
    checkBootTranscript(t, v['now']);
    t['server_id'] = '42';
    expect(() => checkBootTranscript(t, v['now']), throwsFormatException);
    t['server_id'] = 'manual-${s['operation_id']}';
    s['binding'] = 'gw-other';
    expect(() => checkBootTranscript(t, v['now']), throwsFormatException);
  });
  for (final provider in ['hetzner', 'digitalOcean']) {
    test('$provider retains every setup and transcript rejection', () {
      final original = protocolMap(v['commit']['transcript']);
      for (final mutation in <void Function(Map<String, dynamic>)>[
        (t) => t['setup']['provider'] = 'unknown',
        (t) => t['setup']['device']['admin'] = false,
        (t) => t['setup']['url'] = 'http://mailbox.example/e2e/v1',
        (t) => t['setup']['expires'] = t['setup']['issued'] + 1800001,
        (t) => t['setup']['extra'] = true,
        (t) => t['setup']['operation_id'] = 'bad',
        (t) => t['connector']['admin'] = true,
        (t) => t['server_id'] = 'bad/server',
        (t) => t['connector']['id'] = t['setup']['device']['id'],
      ]) {
        final t = protocolMap(jsonDecode(jsonEncode(original)));
        t['setup']['provider'] = provider;
        checkBootTranscript(t, v['now']);
        mutation(t);
        expect(() => checkBootTranscript(t, v['now']), throwsFormatException);
      }
    });
  }
  test('locally issued boot setup still refuses a phone clock rollback', () {
    // Boot setup originates on this phone, unlike a connector-issued QR. The
    // production path requires the peer transcript to match that local setup.
    final setup = protocolMap(v['commit']['transcript']['setup']);
    for (final rollback in [1, 1000, 30000, 60000]) {
      expect(
        () => checkBootSetup(setup, (setup['issued'] as int) - rollback),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'code',
            'pair_expired',
          ),
        ),
      );
    }
  });
  for (final row in v['negative']) {
    test('shared boot negative ${row['id']}', () async {
      final p = protocolMap(jsonDecode(jsonEncode(v['commit'])));
      if (row['path'] != null) {
        final path = (row['path'] as String).split('.');
        dynamic at = p;
        for (final key in path.take(path.length - 1)) {
          at = at[key];
        }
        at[path.last] = row['value'];
      }
      await expectLater(
        verifyBootCommit(
          p,
          unhex(row['secret'] ?? v['secret']),
          row['now'] ?? v['now'],
        ),
        throwsA(
          isA<FormatException>().having((e) => e.message, 'code', row['code']),
        ),
      );
    });
  }
}
