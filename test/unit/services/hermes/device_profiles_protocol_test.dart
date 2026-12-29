// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_payload.dart';
import 'package:unboundchat/services/hermes/hermes_relay_protocol_v3.dart';
import 'package:unboundchat/services/hermes/hermes_relay_wire.dart';

void main() {
  Map<String, dynamic> descriptor([String? extension]) => {
    'protocolVersion': 3,
    'capabilities': [
      'typed_text_actions',
      'typed_text_events',
      'history_gaps',
      'conversation_threads',
      'reply_references',
      'private_media',
      'interactive_prompts',
      'live_stop',
      ?extension,
    ],
    'actions': [
      'send_text',
      'send_reply',
      'send_media',
      'stop_run',
      'answer_prompt',
    ],
    'eventTypes': ['message_created', 'message_edited'],
  };
  for (final extension in [null, 'device_profiles_v1']) {
    test('connector reply validates with extension=$extension', () {
      final body = descriptor(extension);
      expect(
        HermesRelayV3ProtocolDescriptor.fromJson(body).capabilities,
        body['capabilities'],
      );
      validateHermesE2ePayload(
        {
          'kind': 'app_v3',
          'operation': 'protocol_result',
          'request_id': '11' * 16,
          'scope': null,
          'body': body,
          'preview': null,
        },
        sender: '22' * 16,
        endpoint: '33' * 16,
        connector: '22' * 16,
        binding: 'compatibility-test',
      );
    });
  }
  test(
    'encrypted extension does not expand frozen relay capability profiles',
    () {
      final profile = {
        'protocolVersion': 3,
        'deviceId': '11111111-1111-4111-8111-111111111111',
        'deviceGeneration': '22222222-2222-4222-8222-222222222222',
        'capabilityRevision': 1,
        'capabilities': descriptor()['capabilities'],
      };
      expect(
        HermesRelayV3CapabilityProfile.fromJson(profile).capabilities,
        descriptor()['capabilities'],
      );
      expect(
        () => HermesRelayV3CapabilityProfile.fromJson({
          ...profile,
          'capabilities': descriptor('device_profiles_v1')['capabilities'],
        }),
        throwsA(isA<HermesRelayWireException>()),
      );
    },
  );
  test(
    'encrypted negotiation recognizes only the declared additive capability',
    () {
      expect(
        HermesRelayV3ProtocolDescriptor.fromJson(
          descriptor('device_profiles_v1'),
        ).capabilities,
        contains('device_profiles_v1'),
      );
      expect(
        () => HermesRelayV3ProtocolDescriptor.fromJson(
          descriptor('unreviewed_extension'),
        ),
        throwsA(isA<HermesRelayWireException>()),
      );
    },
  );
}
