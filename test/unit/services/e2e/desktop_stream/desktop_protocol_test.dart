// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/e2e/desktop_stream/desktop_protocol.dart';

import 'fixtures.dart';

void main() {
  test('fixture is the exact TypeScript vector file', () {
    expect(
      File('test/fixtures/protocol/desktop-stream-v1.json').readAsBytesSync(),
      File('protocol/vectors/desktop-stream-v1.json').readAsBytesSync(),
    );
  });
  test(
    'signed setup, HPKE unwrap, ack and both directional keys match TS',
    () async {
      final setup = DesktopSetup.decode(setupBytes, context);
      final key = await setup.unwrap(context, await recipient());
      expect(hex(key), vector['seeds']['stream_key']);
      expect(await setup.ack(signPhone), vector['ack']);
      for (final d in vector['directions'] as List) {
        final keys = await DesktopKeys.derive(
          key,
          setup.body,
          d['direction'] as String,
        );
        expect(hex(keys.key), d['key']);
        expect(hex(keys.nonce), d['base_nonce']);
        expect(hex(hpkeNonce(keys.nonce, BigInt.one)), d['first_nonce']);
        keys.destroy();
        expect(keys.key.every((byte) => byte == 0), isTrue);
      }
    },
  );
  test('inbound frames and outbound frame match every TS byte', () async {
    final c = await cipher();
    addTearDown(c.destroy);
    for (final f in (vector['frames'] as List).take(2)) {
      expect(
        hex(await c.open(canonical(f['frame']), () => context)),
        f['plain'],
      );
    }
    final reverse = vector['frames'][2];
    expect(
      parseCanonical(
        await c.seal(unhex(reverse['plain'] as String), () => context),
      ),
      reverse['frame'],
    );
  });
  for (final negative in vector['negatives'] as List) {
    test('TS negative: ${negative['name']}', () async {
      final c = await cipher();
      addTearDown(c.destroy);
      if (negative['accept_first'] == true) {
        await c.open(canonical(vector['frames'][0]['frame']), () => context);
      }
      final current = negative['context'] == null
          ? context
          : DesktopContext.fromJson(
              negative['context'] as Map<String, dynamic>,
            );
      await expectLater(
        c.open(canonical(negative['frame']), () => current),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'code',
            negative['error'],
          ),
        ),
      );
    });
  }
  test(
    'bad tag does not advance sequence; retired cipher cannot reopen',
    () async {
      final c = await cipher();
      final bad = (vector['negatives'] as List).firstWhere(
        (n) => n['name'] == 'tag',
      );
      await expectLater(
        c.open(canonical(bad['frame']), () => context),
        throwsFormatException,
      );
      expect(
        await c.open(canonical(vector['frames'][0]['frame']), () => context),
        unhex(vector['frames'][0]['plain'] as String),
      );
      c.destroy();
      await expectLater(
        c.open(canonical(vector['frames'][1]['frame']), () => context),
        throwsFormatException,
      );
    },
  );
  test(
    'reject unsolicited epoch, wrong phone, signature and noncanonical wire',
    () async {
      final s = jsonDecode(jsonEncode(vector['setup'])) as Map<String, dynamic>;
      s['signature'] = List.filled(128, '0').join();
      final setup = DesktopSetup.decode(canonical(s), context);
      await expectLater(
        setup.unwrap(context, await recipient()),
        throwsFormatException,
      );
      expect(
        () => DesktopSetup.decode(
          utf8.encode(jsonEncode(vector['setup'])),
          context,
        ),
        throwsFormatException,
      );
      expect(
        () => DesktopSetup.decode(List.filled(8193, 32), context),
        throwsFormatException,
      );
      for (final name in [
        'old_epoch',
        'old_membership',
        'wrong_phone',
        'expiry',
      ]) {
        final n = (vector['negatives'] as List).firstWhere(
          (n) => n['name'] == name,
        );
        expect(
          () => DesktopSetup.decode(
            setupBytes,
            DesktopContext.fromJson(n['context'] as Map<String, dynamic>),
          ),
          throwsFormatException,
        );
      }
    },
  );
  test(
    'concurrent operations refused and lifecycle rechecked after crypto',
    () async {
      final c = await cipher();
      addTearDown(c.destroy);
      final one = c.seal([1], () => context);
      await expectLater(c.seal([2], () => context), throwsFormatException);
      await one;
      var current = context;
      final open = c.open(
        canonical(vector['frames'][0]['frame']),
        () => current,
      );
      current = DesktopContext.fromJson(
        vector['negatives'][4]['context'] as Map<String, dynamic>,
      );
      await expectLater(open, throwsFormatException);
    },
  );
}
