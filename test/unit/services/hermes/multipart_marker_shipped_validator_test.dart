// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/hermes_notification_preview.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_payload.dart';
import 'package:unboundchat/services/hermes/hermes_relay_protocol_v3.dart';

void main() {
  const operations = {
    'live': 'event',
    'requested-page': 'events_result',
    'catch-up': 'event',
    'startup': 'events_result',
    'pairing': 'events_result',
    'maximum-page': 'events_result',
  };

  for (final entry in operations.entries) {
    test('shipped validator accepts multipart ${entry.key}', () {
      final fixture =
          jsonDecode(
                File(
                  'connector/test/fixtures/multipart/${entry.key}.json',
                ).readAsStringSync(),
              )
              as Map<String, dynamic>;
      final packets = (fixture['packets'] as List).cast<Map<String, dynamic>>();
      expect(packets, isNotEmpty);
      for (final packet in packets) {
        expect(packet['operation'], entry.value);
        final marker = packet['preview'] as String;
        expect(marker, startsWith('uc-multipart/1\n'));
        expect(utf8.encode(marker), hasLength(lessThanOrEqualTo(999)));
        final bodyBefore = jsonEncode(packet['body']);
        validateHermesE2ePayload(
          packet,
          sender: fixture['connector'] as String,
          endpoint: fixture['endpoint'] as String,
          connector: fixture['connector'] as String,
          binding: fixture['binding'] as String,
        );
        expect(jsonEncode(packet['body']), bodyBefore);
        final body = packet['body'] as Map<String, dynamic>;
        if (entry.value == 'event') {
          expect(HermesRelayV3DurableEvent.fromJson(body).toJson(), body);
        } else {
          expect(HermesRelayV3EventPage.fromJson(body).toJson(), body);
        }
        if (entry.key == 'maximum-page') {
          expect(utf8.encode(marker), hasLength(999));
          expect(body['events'], hasLength(100));
          final unmarked = {...packet, 'preview': null};
          expect(
            utf8.encode(jsonEncode(packet)).length -
                utf8.encode(jsonEncode(unmarked)).length,
            998,
          );
        }
      }

      if (entry.key == 'live') {
        final head = packets.first['body'] as Map<String, dynamic>;
        final preview = buildHermesNotificationPreview(
          inboundAssistant: true,
          title: 'Hermes',
          sender: 'Hermes',
          text: head['content'] as String,
          markdown: true,
        );
        expect(preview, isNotNull);
        expect(preview!.text, isNot(contains('uc-multipart/1')));
      }
    });
  }
}
