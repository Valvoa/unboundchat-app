// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/e2e/protocol/trusted_add_auto.dart';
import 'package:unboundchat/services/e2e/protocol/trusted_add_auto_discovery.dart';

void main() {
  Map<String, dynamic> read(String name) => protocolMap(
    jsonDecode(File('protocol/vectors/$name.json').readAsStringSync()),
  );
  final v = read('trusted-add-auto-v1-r7');
  final discovery = read('trusted-add-auto-v1-r7-adapter')['discovery'];
  final boundary = discovery['boundary'];
  final now = boundary['now'] as int, deadline = boundary['deadline'] as int;
  for (final vector in discovery['responses']) {
    test('byte-exact discovery ${vector['id']}', () async {
      final item = vector['response'];
      final r = protocolMap(item['value']);
      expect(hex(canonical(r)), item['canonical']);
      expect(await TrustedAddAuto.hash(r), item['hash']);
      expect(hex(canonical(r['body'])), vector['body_canonical']);
      final result = await TrustedAddAutoDiscovery.observe(
        r['stage'],
        r['status'],
        protocolMap(r['body']),
        v['code'],
        v['ticket']['origin'],
        now,
      );
      expect(result.kind, vector['expected']['kind']);
      expect(result.code, vector['expected']['code']);
      expect(
        result.action(null, now, deadline).action,
        vector['expected']['action'],
      );
      for (final selected in discovery['selected_modes']) {
        expect(
          result.action(selected['revision'], now, deadline).action,
          selected['action'],
        );
        expect(
          result.action(selected['revision'], deadline, deadline).action,
          selected['action'],
        );
      }
      expect(
        result.action(null, deadline, deadline).action,
        boundary['expired_action'],
      );
      expect(
        result.action(null, deadline, deadline).code,
        boundary['expired_code'],
      );
    });
  }
  for (final vector in discovery['candidates']) {
    test('discovery candidate ${vector['id']}', () async {
      final record = protocolMap(jsonDecode(jsonEncode(v['record'])));
      for (final patch in vector['patches']) {
        dynamic target = record;
        final path = patch['path'] as List;
        for (final key in path.take(path.length - 1)) {
          target = target[key];
        }
        target[path.last] = patch['value'];
      }
      final result = await TrustedAddAutoDiscovery.observe(
        'fetch',
        200,
        {
          'records': [record],
        },
        v['code'],
        v['ticket']['origin'],
        vector['at_expiry'] == true ? v['ticket']['expires'] : now,
      );
      expect(result.kind, vector['kind']);
      expect(result.code, vector['code']);
      expect(result.action(null, now, deadline).action, vector['action']);
      if (result.ticket != null) expect(result.ticket, v['ticket']);
    });
  }
  for (final vector in discovery['transport']) {
    test('discovery ${vector['kind']} retains mode', () {
      final result = AddAutoDiscovery(vector['kind'], vector['code']);
      expect(result.action(null, now, deadline).action, vector['action']);
      expect(result.permitsLegacy, false);
      expect(result.action(7, now, deadline).action, 'resume_r7');
    });
  }
  test(
    'unrelated invalid candidate cannot hide a valid ticket; ambiguity fails',
    () async {
      final unrelated = protocolMap(jsonDecode(jsonEncode(v['record'])));
      unrelated['header']['record_id'] = 'ff' * 16;
      unrelated['header']['locator'] = 'ZZ';
      final result = await TrustedAddAutoDiscovery.observe(
        'fetch',
        200,
        {
          'records': [unrelated, v['record']],
        },
        v['code'],
        v['ticket']['origin'],
        now,
      );
      expect(result.ticket, v['ticket']);
      final second = await TrustedAddAuto.sealRecord(v['code'], {
        ...protocolMap(v['ticket']),
        'record_id': 'ee' * 16,
      });
      final conflict = await TrustedAddAutoDiscovery.observe(
        'fetch',
        200,
        {
          'records': [v['record'], second],
        },
        v['code'],
        v['ticket']['origin'],
        now,
      );
      expect(conflict.kind, 'conflict');
      expect(conflict.code, 'protocol_conflict');
    },
  );
}
