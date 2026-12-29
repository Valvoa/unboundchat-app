// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/hermes/hermes_relay_media.dart';

const _gateway = 'gw-a3-synthetic-media-host';
const _id = '11111111-1111-4111-8111-111111111111';
const _other = '22222222-2222-4222-8222-222222222222';
final _hash = 'ab' * 32;
Map<String, Object?> _upload() => {
  'accountGeneration': _id,
  'gatewayGeneration': _id,
  'deviceId': _id,
  'deviceGeneration': _id,
  'channelId': _id,
  'clientMessageId': _id,
  'direction': 'app_to_hermes',
  'mediaKind': 'document',
  'mime': 'text/plain',
  'filename': 'Čaj ☕.txt',
  'size': 3,
  'declaredSha256': _hash,
};
Map<String, Object?> _send() => {
  'type': 'send_media',
  'channelId': _id,
  'clientMessageId': _id,
  'mediaActionId': _id,
  'mediaId': _id,
  'mediaKind': 'document',
  'caption': '',
};
Map<String, Object?> _status(String state) => {
  'protocolVersion': 2,
  'type': 'media_action_status',
  'gatewayId': _gateway,
  'mediaActionId': _id,
  'mediaId': _id,
  'state': state,
  'uploadIntent': _upload(),
  'sendIntent': state == 'committed' ? _send() : null,
  'verifiedSha256': ['ready', 'committed'].contains(state) ? _hash : null,
  'acceptedResult': state == 'committed'
      ? {
          'protocolVersion': 2,
          'type': 'message_accepted',
          'gatewayId': _gateway,
          'channelId': _id,
          'messageId': _id,
          'bufferId': _id,
          'eventId': _other,
          'sequence': 1,
        }
      : null,
};

void main() {
  test('stock relay IDs stay bounded without requiring UUID format', () {
    const stockMessage = 'bc25a56ce3494d29839fd4d980d0965d';
    expect(
      HermesRelayMediaActionStatus.fromJson(_status('committed')).gatewayId,
      _gateway,
    );
    expect(
      HermesRelayMediaSendIntent.fromJson({
        ..._send(),
        'replyToMessageId': stockMessage,
      }).json['replyToMessageId'],
      stockMessage,
    );
    for (final invalid in [null, 7, '', 'x' * 201]) {
      expect(
        () => HermesRelayMediaActionStatus.fromJson({
          ..._status('ready'),
          'gatewayId': invalid,
        }),
        throwsA(anything),
      );
      expect(
        () => HermesRelayMediaSendIntent.fromJson({
          ..._send(),
          'replyToMessageId': invalid,
        }),
        throwsA(anything),
      );
    }
    expect(
      () => HermesRelayMediaUploadIntent.fromJson({
        ..._upload(),
        'gatewayGeneration': _gateway,
      }),
      throwsA(anything),
    );
  });

  test(
    'media context checks every requested identity and immutable quartet',
    () {
      final json = <String, Object?>{
        'protocolVersion': 2,
        'type': 'media_context',
        'gatewayId': _gateway,
        'accountGeneration': _id,
        'gatewayGeneration': _id,
        'deviceId': _id,
        'deviceGeneration': _id,
        'capabilityRevision': 7,
      };
      final context = HermesRelayMediaContext.fromJson(json);
      expect(
        context.matchesRequest(
          gatewayId: _gateway,
          deviceId: _id,
          deviceGeneration: _id,
          capabilityRevision: 7,
        ),
        isTrue,
      );
      expect(
        context.matchesRequest(
          gatewayId: _gateway,
          deviceId: _id,
          deviceGeneration: _id,
          capabilityRevision: 8,
        ),
        isFalse,
      );
      for (final field in ['gatewayId', 'deviceId', 'deviceGeneration']) {
        final changed = HermesRelayMediaContext.fromJson({
          ...json,
          field: _other,
        });
        expect(
          changed.matchesRequest(
            gatewayId: _gateway,
            deviceId: _id,
            deviceGeneration: _id,
            capabilityRevision: 7,
          ),
          isFalse,
        );
      }
      expect(
        context.ownsUpload(HermesRelayMediaUploadIntent.fromJson(_upload())),
        isTrue,
      );
      for (final field in [
        'accountGeneration',
        'gatewayGeneration',
        'deviceId',
        'deviceGeneration',
      ]) {
        expect(
          context.ownsUpload(
            HermesRelayMediaUploadIntent.fromJson({
              ..._upload(),
              field: _other,
            }),
          ),
          isFalse,
        );
      }
      for (final revision in [-1, 1.5, 9007199254740992, null, '7']) {
        expect(
          () => HermesRelayMediaContext.fromJson({
            ...json,
            'capabilityRevision': revision,
          }),
          throwsA(anything),
        );
      }
      expect(
        () =>
            HermesRelayMediaContext.fromJson({...json, 'secret': 'unexpected'}),
        throwsA(anything),
      );
    },
  );
  for (final state in HermesRelayMediaActionState.values) {
    test('accepts the exact ${state.wireName} journal shape', () {
      final result = HermesRelayMediaActionStatus.fromJson(
        _status(state.wireName),
      );
      expect(result.state, state);
      expect(
        result.acceptedResult != null,
        state == HermesRelayMediaActionState.committed,
      );
      expect(
        result.matchesUpload(
          gatewayId: _gateway,
          mediaActionId: _id,
          intent: HermesRelayMediaUploadIntent.fromJson(_upload()),
        ),
        isTrue,
      );
    });
  }
  test('unreserved cancellation is not proof of an uploaded intent', () {
    final json = _status('cancelled')
      ..['mediaId'] = null
      ..['uploadIntent'] = null;
    final result = HermesRelayMediaActionStatus.fromJson(json);
    expect(
      result.matchesUpload(
        gatewayId: _gateway,
        mediaActionId: _id,
        intent: HermesRelayMediaUploadIntent.fromJson(_upload()),
      ),
      isFalse,
    );
    for (final state in HermesRelayMediaActionState.values) {
      if (state == HermesRelayMediaActionState.cancelled) continue;
      expect(
        () => HermesRelayMediaActionStatus.fromJson({
          ...json,
          'state': state.wireName,
        }),
        throwsA(anything),
      );
    }
  });
  test(
    'rejects partial evidence, unknown fields and contradictory readiness',
    () {
      final mutations = <Map<String, Object?>>[
        {..._status('ready'), 'uploadIntent': null},
        {..._status('ready'), 'mediaId': null},
        {..._status('ready'), 'verifiedSha256': null},
        {..._status('ready'), 'verifiedSha256': 'cd' * 32},
        {..._status('ready'), 'sendIntent': _send()},
        {..._status('retryable'), 'verifiedSha256': _hash},
        {..._status('committed'), 'acceptedResult': null},
        {..._status('committed'), 'sendIntent': null},
        {..._status('ready'), 'unrecognized': true},
        {..._status('ready'), 'protocolVersion': 2.0},
        {..._status('ready'), 'state': 'expired'},
      ];
      for (final value in mutations) {
        expect(
          () => HermesRelayMediaActionStatus.fromJson(value),
          throwsA(anything),
        );
      }
    },
  );
  test('committed evidence must agree internally on every action identity', () {
    for (final field in [
      'mediaActionId',
      'mediaId',
      'channelId',
      'clientMessageId',
    ]) {
      final json = _status('committed')
        ..['sendIntent'] = {..._send(), field: _other};
      expect(
        () => HermesRelayMediaActionStatus.fromJson(json),
        throwsA(anything),
      );
    }
    for (final field in ['gatewayId', 'channelId', 'messageId']) {
      final json = _status('committed');
      json['acceptedResult'] = {
        ...json['acceptedResult']! as Map<String, Object?>,
        field: _other,
      };
      expect(
        () => HermesRelayMediaActionStatus.fromJson(json),
        throwsA(anything),
      );
    }
  });
  test('reconciliation compares the complete frozen intent', () {
    final result = HermesRelayMediaActionStatus.fromJson(_status('ready'));
    for (final field in [
      'accountGeneration',
      'gatewayGeneration',
      'deviceId',
      'deviceGeneration',
      'channelId',
      'clientMessageId',
    ]) {
      expect(
        result.matchesUpload(
          gatewayId: _gateway,
          mediaActionId: _id,
          intent: HermesRelayMediaUploadIntent.fromJson({
            ..._upload(),
            field: _other,
          }),
        ),
        isFalse,
      );
    }
    expect(
      result.matchesUpload(
        gatewayId: _other,
        mediaActionId: _id,
        intent: HermesRelayMediaUploadIntent.fromJson(_upload()),
      ),
      isFalse,
    );
    expect(
      result.matchesUpload(
        gatewayId: _gateway,
        mediaActionId: _other,
        intent: HermesRelayMediaUploadIntent.fromJson(_upload()),
      ),
      isFalse,
    );
    for (final patch in [
      {'filename': 'different.txt'},
      {'size': 4},
      {'declaredSha256': 'cd' * 32},
      {'mime': 'text/csv'},
    ]) {
      expect(
        result.matchesUpload(
          gatewayId: _gateway,
          mediaActionId: _id,
          intent: HermesRelayMediaUploadIntent.fromJson({
            ..._upload(),
            ...patch,
          }),
        ),
        isFalse,
      );
    }
  });
  test('filename is canonical UTF-8 base64url without a raw header', () {
    final intent = HermesRelayMediaUploadIntent.fromJson(_upload());
    final headers = intent.headers(_id);
    expect(headers.containsKey('X-Media-Filename'), isFalse);
    expect(
      headers['X-Media-Filename-Utf8'],
      base64Url.encode(utf8.encode('Čaj ☕.txt')).replaceAll('=', ''),
    );
    expect(headers['Content-Length'], '3');
    expect(() => intent.json['size'] = 7, throwsUnsupportedError);
    for (final name in [
      '',
      '.',
      '..',
      'a/b',
      'a\\b',
      'a\n',
      '\ud800',
      'x' * 256,
    ]) {
      expect(
        () => HermesRelayMediaUploadIntent.fromJson({
          ..._upload(),
          'filename': name,
        }),
        throwsA(anything),
      );
    }
  });
  test('send identity requires a caption and omits an absent reply target', () {
    final intent = HermesRelayMediaSendIntent.fromJson(_send());
    expect(intent.json['caption'], '');
    expect(intent.json.containsKey('replyToMessageId'), isFalse);
    expect(
      () => HermesRelayMediaSendIntent.fromJson({
        ..._send(),
        'replyToMessageId': null,
      }),
      throwsA(anything),
    );
    expect(
      () => HermesRelayMediaSendIntent.fromJson(_send()..remove('caption')),
      throwsA(anything),
    );
    expect(
      () => HermesRelayMediaSendIntent.fromJson({
        ..._send(),
        'caption': 'x' * 4097,
      }),
      throwsA(anything),
    );
    expect(
      intent.matches(
        HermesRelayMediaSendIntent.fromJson({..._send(), 'caption': 'edited'}),
      ),
      isFalse,
    );
  });
}
