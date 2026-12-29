// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/e2e/protocol/trusted_add_auto.dart';
import 'package:unboundchat/services/e2e/protocol/trusted_add_auto_adapter.dart';

void main() {
  Map<String, dynamic> read(String path) => protocolMap(
    jsonDecode(File('protocol/vectors/$path').readAsStringSync()),
  );
  final v = read('trusted-add-auto-v1-r7-adapter.json');
  final crypto = read('trusted-add-auto-v1-r7.json');
  Map<String, dynamic> clone(dynamic value) =>
      protocolMap(jsonDecode(jsonEncode(value)));
  Map<String, dynamic> frame(String type) => clone(
    (v['frames'] as List).firstWhere(
      (f) => f['value']['type'] == type,
    )['value'],
  );
  const a = TrustedAddAutoAdapter.checkFrame;

  for (final item in [...v['frames'], ...v['packet_terminal']['frames']]) {
    test(
      'r7 adapter exact frame ${item['value']['type']} ${item['hash']}',
      () async {
        final value = protocolMap(item['value']);
        expect(hex(canonical(value)), item['canonical']);
        expect(await TrustedAddAuto.hash(value), item['hash']);
        expect(
          TrustedAddAutoAdapter.decodeFrame(unhex(item['canonical'])),
          value,
        );
        expect(() => a({...value, 'extra': false}), throwsFormatException);
        for (final key in value.keys) {
          final bad = {...value}..remove(key);
          expect(() => a(bad), throwsFormatException, reason: key);
        }
      },
    );
  }
  for (final step in v['grouped_r6_lifecycle']['steps']) {
    for (final side in ['request', 'reply']) {
      test('grouped r6 exact ${step['id']} $side', () async {
        final item = step[side];
        final value = protocolMap(item['value']);
        expect(hex(canonical(value)), item['canonical']);
        expect(await TrustedAddAuto.hash(value), item['hash']);
        expect(
          TrustedAddAutoAdapter.decodeFrame(unhex(item['canonical'])),
          value,
        );
      });
    }
  }
  test('App and Bootstrap inventories reject unknown and name lookalikes', () {
    for (final group in ['apps', 'bootstraps']) {
      for (final item in v[group]) {
        final value = protocolMap(item['value']);
        for (final name in [
          'unknown',
          'x${value['operation']}',
          '${value['operation']}_x',
        ]) {
          expect(() {
            if (group == 'apps') {
              TrustedAddAutoAdapter.checkAppBody(
                name,
                protocolMap(value['body']),
              );
            } else {
              TrustedAddAutoAdapter.checkBootstrap({
                ...value,
                'operation': name,
              });
            }
          }, throwsFormatException);
        }
      }
    }
  });
  for (final item in v['negatives']) {
    test('r7 adapter shared negative ${item['id']}', () {
      final bad = frame(item['type']);
      dynamic target = bad;
      final path = item['path'] as List;
      for (final key in path.take(path.length - 1)) {
        target = target[key];
      }
      target[path.last] = item['value'];
      expect(() => a(bad), throwsFormatException);
    });
  }
  for (final group in ['bootstraps', 'apps', 'http']) {
    for (final item in v[group]) {
      test(
        'r7 adapter exact $group ${item['value']['operation'] ?? item['value']['kind']}',
        () async {
          final value = protocolMap(item['value']);
          expect(hex(canonical(value)), item['canonical']);
          expect(await TrustedAddAuto.hash(value), item['hash']);
          void check(Map<String, dynamic> value) {
            switch (group) {
              case 'bootstraps':
                TrustedAddAutoAdapter.checkBootstrap(value);
              case 'apps':
                TrustedAddAutoAdapter.checkAppBody(
                  value['operation'],
                  protocolMap(value['body']),
                );
              case 'http':
                TrustedAddAutoAdapter.checkHttpBody(
                  value['kind'],
                  protocolMap(value['body']),
                );
            }
          }

          check(value);
          final bad = clone(value);
          bad['body']['extra'] = true;
          expect(() => check(bad), throwsFormatException);
        },
      );
    }
  }
  test(
    'canonical ingress rejects duplicates, whitespace, negative zero and invalid UTF-8',
    () {
      for (final bytes in [
        protocolText(
          '{"type":"add_auto_work_ready","request_id":"${'00' * 16}","request_id":"${'00' * 16}"}',
        ),
        [32, ...canonical(frame('add_auto_work_ready'))],
        protocolText(
          '{"channel":"status","limit":-0,"type":"add_auto_read_poll"}',
        ),
        [255],
      ]) {
        expect(
          () => TrustedAddAutoAdapter.decodeFrame(bytes),
          throwsFormatException,
        );
      }
    },
  );
  test('publication binds both original headers and route digest', () async {
    final route = protocolMap(v['route']), put = frame('add_auto_group_put');
    expect(await TrustedAddAutoAdapter.verifyPut(route, put), {
      'r6_record_hash': await TrustedAddAuto.hash(put['r6_record']),
      'r7_record_hash': await TrustedAddAuto.hash(put['r7_record']),
    });
    for (final mutate in <void Function(Map<String, dynamic>)>[
      (p) => p['route_hash'] = 'aa' * 32,
      (p) => p['r6_record']['header']['expires']++,
      (p) => p['r7_record']['header']['record_salt'] = 'aa' * 16,
      (p) => p['group_id'] = 'aa' * 16,
    ]) {
      final bad = clone(put);
      mutate(bad);
      await expectLater(
        TrustedAddAutoAdapter.verifyPut(route, bad),
        throwsFormatException,
      );
    }
  });
  test('snapshot replay only advances null TH and proposal keys once', () {
    final context = protocolMap(v['context']), plan = protocolMap(v['plan']);
    final early = {...context, 'transcript_hash': null};
    TrustedAddAutoAdapter.checkSnapshotReplay('context', early, context);
    expect(
      () =>
          TrustedAddAutoAdapter.checkSnapshotReplay('context', context, early),
      throwsFormatException,
    );
    final before = clone(plan);
    for (final s in before['survivors']) {
      s['proposal_key'] = null;
    }
    TrustedAddAutoAdapter.checkSnapshotReplay('plan', before, plan);
    expect(
      () => TrustedAddAutoAdapter.checkSnapshotReplay('plan', plan, before),
      throwsFormatException,
    );
    for (final key in ['packet_hash', 'offer_hash', 'pair_id']) {
      final bad = {...context, key: 'aa' * (key == 'pair_id' ? 16 : 32)};
      expect(
        () =>
            TrustedAddAutoAdapter.checkSnapshotReplay('context', context, bad),
        throwsFormatException,
      );
    }
  });
  test('ticket pages bind cursor, limit and mode without page consumption', () {
    final poll = frame('add_auto_ticket_poll');
    final page = frame('add_auto_ticket_packets');
    TrustedAddAutoAdapter.checkTicketPage(poll, page);
    for (final bad in [
      {...page, 'after': 1},
      {...page, 'next': 0},
      {...page, 'packets': [], 'more': true},
      {...page, 'packets': (page['packets'] as List).reversed.toList()},
    ]) {
      expect(
        () => TrustedAddAutoAdapter.checkTicketPage(poll, bad),
        throwsFormatException,
      );
    }
    expect(
      () => TrustedAddAutoAdapter.checkTicketPage({...poll, 'limit': 1}, page),
      throwsFormatException,
    );
    final r6 = clone(page);
    r6['packets'][0]['revision'] = 6;
    expect(() => a(r6), throwsFormatException);
  });
  test('RPC receipt correlation rejects late IDs and mutation smuggling', () {
    final rpc = frame('add_auto_rpc'), reply = frame('add_auto_rpc_result');
    final expected = {
      'group_id': v['route']['group_id'],
      'route_hash': reply['response']['route_hash'],
    };
    TrustedAddAutoAdapter.checkRpcReply(
      reply,
      rpc['request_id'],
      'add_auto_group_registered',
      expected,
    );
    expect(
      () => TrustedAddAutoAdapter.checkRpcReply(
        reply,
        'aa' * 16,
        'add_auto_group_registered',
        expected,
      ),
      throwsFormatException,
    );
    expect(
      () => TrustedAddAutoAdapter.checkRpcReply(
        reply,
        rpc['request_id'],
        'add_auto_group_closed',
        expected,
      ),
      throwsFormatException,
    );
    for (final inner in [
      rpc,
      frame('add_auto_group_put'),
      frame('add_auto_evidence_fetch'),
    ]) {
      expect(() => a({...rpc, 'frame': inner}), throwsFormatException);
    }
  });
  for (final item in v['historical']) {
    test('saved-key evidence authorization ${item['id']}', () async {
      final route = protocolMap(v['route']);
      final context = item['context'] == null
          ? null
          : protocolMap(item['context']);
      final plan = item['plan'] == null ? null : protocolMap(item['plan']);
      final request = protocolMap(item['request']);
      final current = item['current'] == null
          ? null
          : protocolMap(item['current']);
      expect(
        await TrustedAddAutoAdapter.authorizeEvidence(
          route,
          context,
          plan,
          request,
          item['now'],
          current: current,
        ),
        item['key'],
      );
      await expectLater(
        TrustedAddAutoAdapter.authorizeEvidence(
          route,
          context,
          plan,
          {...request, 'signature': '00' * 64},
          item['now'],
          current: current,
        ),
        throwsFormatException,
      );
    });
  }
  test(
    'genuine signer cannot borrow another saved plan, group or recipient',
    () async {
      final survivor = (v['historical'] as List).firstWhere(
        (h) => h['id'] == 'survivor_after_grace',
      );
      for (final patch in [
        {'predecessor_hash': 'aa' * 32},
        {'group_id': 'aa' * 16},
        {'plan_start_hash': 'aa' * 32},
        {'pair_id': null},
        {'transcript_hash': null},
        {'device_id': crypto['device']['id']},
      ]) {
        final request = await TrustedAddAuto.signMessage('evidence-request', {
          ...protocolMap(survivor['request']['body']),
          ...patch,
        }, unhex(crypto['seeds']['survivor']));
        await expectLater(
          TrustedAddAutoAdapter.authorizeEvidence(
            protocolMap(v['route']),
            protocolMap(v['context']),
            protocolMap(v['plan']),
            request,
            survivor['now'],
          ),
          throwsFormatException,
        );
      }
    },
  );
  test(
    'bootstrap B loses historical read at exact grace; proposal key must be accepted',
    () async {
      final b = (v['historical'] as List).firstWhere(
        (h) => h['id'] == 'b_before_challenge_in_grace',
      );
      await expectLater(
        TrustedAddAutoAdapter.authorizeEvidence(
          protocolMap(v['route']),
          protocolMap(b['context']),
          null,
          protocolMap(b['request']),
          v['route']['expires'] + 600000,
        ),
        throwsFormatException,
      );
      final proposal = (v['historical'] as List).firstWhere(
        (h) => h['id'] == 'accepted_proposal_after_grace',
      );
      final noProposal = clone(v['plan']);
      for (final s in noProposal['survivors']) {
        s['proposal_key'] = null;
      }
      await expectLater(
        TrustedAddAutoAdapter.authorizeEvidence(
          protocolMap(v['route']),
          protocolMap(v['context']),
          noProposal,
          protocolMap(proposal['request']),
          proposal['now'],
        ),
        throwsFormatException,
      );
    },
  );
}
