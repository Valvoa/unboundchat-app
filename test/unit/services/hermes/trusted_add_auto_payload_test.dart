// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_payload.dart';
import 'package:unboundchat/services/hermes/hermes_relay_protocol_v3.dart';

void main() {
  final v = protocolMap(
    jsonDecode(
      File(
        'protocol/vectors/trusted-add-auto-v1-r7-adapter.json',
      ).readAsStringSync(),
    ),
  );
  final crypto = protocolMap(
    jsonDecode(
      File('protocol/vectors/trusted-add-auto-v1-r7.json').readAsStringSync(),
    ),
  );
  final connector = crypto['predecessor']['body']['connector']['id'] as String;
  final endpoint = crypto['requester'] as String;
  final app = protocolMap(v['device_added_delivery']['app']);
  void check(Map<String, dynamic> p, String sender) => validateHermesE2ePayload(
    p,
    sender: sender,
    endpoint: endpoint,
    connector: connector,
    binding: 'gw-vector',
  );
  test(
    'ordinary event is a closed connector-only App with no preview/scope',
    () {
      check(app, connector);
      expect(() => check(app, endpoint), throwsFormatException);
      for (final negative in v['device_added_negatives']) {
        final bad = protocolMap(jsonDecode(jsonEncode(app)));
        dynamic cursor = bad;
        final path = negative['path'] as List;
        for (final key in path.take(path.length - 1)) {
          cursor = cursor[key];
        }
        cursor[path.last] = negative['value'];
        expect(() => check(bad, connector), throwsFormatException);
      }
    },
  );
  test('descriptor retains the exact negotiated r7 capability decoder', () {
    HermesRelayV3ProtocolDescriptor.fromJson({
      'protocolVersion': 3,
      'capabilities': [
        'typed_text_actions',
        'typed_text_events',
        'history_gaps',
        'conversation_threads',
        'trusted_add_auto_v1_r7',
      ],
      'actions': ['send_text'],
      'eventTypes': ['message_created', 'message_edited'],
    });
  });
  test('production flag blocks an outgoing r7 acceptance', () {
    expect(
      () => check({
        'kind': 'app_v3',
        'operation': 'protocol',
        'request_id': 'dd' * 16,
        'scope': {
          'deviceId': 'aaaaaaaa-aaaa-4aaa-aaaa-aaaaaaaaaaaa',
          'deviceGeneration': 'bbbbbbbb-bbbb-4bbb-bbbb-bbbbbbbbbbbb',
          'capabilityRevision': 1,
        },
        'body': {
          'maxVersion': 3,
          'accept': ['trusted_add_auto_v1_r7'],
        },
        'preview': null,
      }, endpoint),
      throwsFormatException,
    );
  });
}
