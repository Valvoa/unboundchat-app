// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/services/hermes/hermes_relay_wire.dart';

const _id = '11111111-1111-4111-8111-111111111111';
Map<String, Object?> _event({
  Map<String, Object?>? file,
  Map<String, Object?>? recipient,
  String caption = '',
}) => {
  'eventId': 'event',
  'sequence': 1,
  'createdAt': 1,
  'type': 'message_created',
  'gatewayId': 'gateway',
  'channelId': 'channel',
  'messageId': _id,
  'direction': 'app_to_hermes',
  'content': caption,
  'metadata': {
    'version': 3,
    'contentKind': 'media',
    'textFormat': 'plain',
    'media':
        file ??
        {
          'mediaId': _id,
          'kind': 'document',
          'mime': 'text/plain',
          'filename': 'Synthetic.txt',
          'size': 3,
          'sha256': 'ab' * 32,
        },
    'recipient':
        recipient ??
        {
          'deviceId': _id,
          'deviceGeneration': _id,
          'capabilityRevisionAtEvent': 1,
          'responsibility': 'media_required',
        },
  },
};
HermesRelayEventDto _parse(Map<String, Object?> data) =>
    HermesRelayEventDto.fromV2Json(
      data,
      effectiveCapabilities: const {'private_media'},
    );

void main() {
  test(
    'authenticated sender echo retains exact receipt facts and empty caption',
    () {
      final event = _parse(_event()).toRemoteEvent();
      expect(event.direction, HermesMessageDirection.outbound);
      expect(event.clientMessageId, _id);
      expect(event.text, isEmpty);
      expect(event.media!.deviceGeneration, _id);
      expect(event.media!.mediaId, _id);
      expect(
        event.media!.responsibility,
        HermesMediaResponsibility.mediaRequired,
      );
      expect(event.metadata!.version, 2);
    },
  );
  test(
    'default negotiation rejects media; fallback text never fabricates it',
    () {
      expect(
        () => HermesRelayEventDto.fromV2Json(_event()),
        throwsA(isA<HermesRelayWireException>()),
      );
      final fallback = _event(caption: 'File unavailable')
        ..['metadata'] = {
          'version': 1,
          'contentKind': 'text',
          'textFormat': 'plain',
        };
      expect(
        HermesRelayEventDto.fromV2Json(fallback).toRemoteEvent().media,
        isNull,
      );
    },
  );
  test(
    'closed file and recipient facts reject malformed or excessive values',
    () {
      for (final change in <Map<String, Object?>>[
        {'size': 3.0},
        {'size': 0},
        {'size': 25 * 1024 * 1024 + 1},
        {'sha256': 'AB' * 32},
        {'mime': 'image/png'},
        {'filename': '../file'},
        {'kind': 'unknown'},
        {'mediaId': 'not-a-uuid'},
        {'url': 'https://invalid.example'},
      ]) {
        final file = {
          'mediaId': _id,
          'kind': 'document',
          'mime': 'text/plain',
          'filename': 'Synthetic.txt',
          'size': 3,
          'sha256': 'ab' * 32,
          ...change,
        };
        expect(
          () => _parse(_event(file: file)),
          throwsA(isA<HermesRelayWireException>()),
        );
      }
      for (final change in <Map<String, Object?>>[
        {'capabilityRevisionAtEvent': 1.0},
        {'capabilityRevisionAtEvent': 0},
        {'deviceGeneration': 'bad'},
        {'responsibility': 'saved'},
        {'saved': true},
      ]) {
        final recipient = {
          'deviceId': _id,
          'deviceGeneration': _id,
          'capabilityRevisionAtEvent': 1,
          'responsibility': 'media_required',
          ...change,
        };
        expect(
          () => _parse(_event(recipient: recipient)),
          throwsA(isA<HermesRelayWireException>()),
        );
      }
      expect(
        () => _parse(_event(caption: '😀' * 2049)),
        throwsA(isA<HermesRelayWireException>()),
      );
      expect(
        () => _parse(_event(caption: String.fromCharCode(0xd800))),
        throwsA(isA<HermesRelayWireException>()),
      );
    },
  );
}
