// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/hermes/hermes_relay_capabilities.dart';
import 'package:unboundchat/services/hermes/hermes_relay_protocol.dart';

void main() {
  test('app offers and registers v1, v2 and v3 on supporting relays', () {
    final descriptor = HermesRelayProtocolDescriptor.fromJson({
      'protocolVersion': 2,
      'capabilities': [
        ...hermesRelayRequiredBaseCapabilities.map((entry) => entry.wireName),
        'ui_blocks_v1',
        'ui_blocks_v2',
        'ui_blocks_v3',
      ],
      'actions': ['send_text'],
      'eventTypes': ['message_created', 'message_edited'],
    });
    expect(
      hermesRelaySupportedCapabilities.map((entry) => entry.wireName),
      containsAll(['ui_blocks_v1', 'ui_blocks_v2', 'ui_blocks_v3']),
    );
    expect(
      hermesDesiredOptionalCapabilities(
        descriptor,
      ).map((entry) => entry.wireName),
      ['ui_blocks_v1', 'ui_blocks_v2', 'ui_blocks_v3'],
    );
  });

  for (final names in [
    ['ui_blocks_v1'],
    ['ui_blocks_v1', 'ui_blocks_v2'],
  ]) {
    test('old relays register only $names', () {
      final descriptor = HermesRelayProtocolDescriptor.fromJson({
        'protocolVersion': 2,
        'capabilities': [
          ...hermesRelayRequiredBaseCapabilities.map((entry) => entry.wireName),
          ...names,
        ],
        'actions': ['send_text'],
        'eventTypes': ['message_created', 'message_edited'],
      });
      expect(
        hermesDesiredOptionalCapabilities(
          descriptor,
        ).map((entry) => entry.wireName),
        names,
      );
    });
  }
}
