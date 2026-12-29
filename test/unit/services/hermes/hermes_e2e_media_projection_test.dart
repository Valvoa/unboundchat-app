// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_event_projection.dart';

void main() {
  test('local media UUID does not replace the authenticated wire file ID', () {
    final event = protocolMap(
      jsonDecode(
        File(
          'relay/test/fixtures/app-contract/v3-durable-event.json',
        ).readAsStringSync(),
      )['sample'],
    );
    event['metadata'] = protocolMap(
      jsonDecode(
        File(
          'relay/test/fixtures/app-contract/v3-durable-event-metadata-media.json',
        ).readAsStringSync(),
      )['sample']['metadata'],
    );
    final wireId = 'ab' * 16;
    event['metadata']['media']['mediaId'] = wireId;
    final before = canonicalString(event);
    const localId = '11111111-1111-4111-8111-111111111111';
    final local = hermesE2eRemoteEvent(
      event,
      event['gatewayId'] as String,
      mediaStorageId: localId,
    );
    expect(local.media!.mediaId, localId);
    expect(local.media!.e2eFileId, isFalse);
    expect(canonicalString(event), before);
    expect(
      hermesE2eRemoteEvent(event, event['gatewayId'] as String).media!.mediaId,
      wireId,
    );
  });
}
