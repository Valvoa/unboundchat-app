// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_payload.dart';
import 'package:unboundchat/services/hermes/hermes_relay_protocol_v3.dart';
import 'package:unboundchat/services/hermes/hermes_relay_wire.dart';

Map<String, Object?> _object(Object? value) =>
    Map<String, Object?>.from(value as Map);
final _fixtures = <String, Map<String, Object?>>{};
const _contracts = <String, String>{
  'ack-media-failed-request': 'AckRequest',
  'ack-media-failed-result': 'AckResult',
  'ack-media-request': 'AckRequest',
  'ack-media-result': 'AckResult',
  'ack-request': 'AckRequest',
  'ack-result': 'AckResult',
  'address': 'ConversationAddress',
  'answer-prompt': 'AnswerPromptAction',
  'capability-profile-request': 'CapabilityProfileRequest',
  'capability-profile-update': 'CapabilityProfile',
  'capability-profile': 'CapabilityProfile',
  'conversation-list-last-page': 'ConversationListPage',
  'conversation-list-page': 'ConversationListPage',
  'delete-request': 'DeleteConversationRequest',
  'delete-result': 'ConversationDescriptor',
  'descriptor-agent-thread': 'ConversationDescriptor',
  'descriptor-child': 'ConversationDescriptor',
  'descriptor-cron': 'ConversationDescriptor',
  'descriptor-deleted': 'ConversationDescriptor',
  'descriptor-legacy-root': 'ConversationDescriptor',
  'descriptor-thread': 'ConversationDescriptor',
  'device-registration-request': 'DeviceRegistrationRequest',
  'device-registration': 'DeviceRegistration',
  'durable-event-metadata-media': 'DurableEvent',
  'durable-event-metadata-prompt': 'DurableEvent',
  'durable-event-metadata-rich-reactions': 'DurableEvent',
  'durable-event-metadata-rich-reply': 'DurableEvent',
  'durable-event-metadata-rich': 'DurableEvent',
  'durable-event': 'DurableEvent',
  'durable-frame': 'DurableFrame',
  'error-conversation-deleted': 'ConversationError',
  'error-conversation-identity-quota-exceeded': 'ConversationError',
  'error-conversation-not-found': 'ConversationError',
  'error-conversation-quota-exceeded': 'ConversationError',
  'error-idempotency-conflict': 'ConversationError',
  'error-revision-conflict': 'ConversationError',
  'error-topology-changed': 'ConversationError',
  'events-empty': 'EventPage',
  'events-gap': 'EventPage',
  'events-page': 'EventPage',
  'events-query': 'EventsQuery',
  'gap-complete': 'HistoryGap',
  'gap-incomplete': 'HistoryGap',
  'list-query-next': 'ConversationListQuery',
  'list-query': 'ConversationListQuery',
  'live-clear': 'TransientStatusClear',
  'live-frame-with-turn-id': 'LiveFrame',
  'live-frame': 'LiveFrame',
  'live-reset': 'TransientStatusReset',
  'live-status': 'TransientStatus',
  'media-download-query': 'MediaDownloadQuery',
  'media-status-unknown': 'MediaActionStatus',
  'media-status': 'MediaActionStatus',
  'media-upload-intent': 'MediaUploadIntent',
  'message-accepted': 'MessageAccepted',
  'patch-clear-title': 'PatchConversationRequest',
  'patch-request': 'PatchConversationRequest',
  'patch-result': 'ConversationDescriptor',
  'preview-read': 'PreviewReadQuery',
  'prompt-answer-accepted': 'PromptAnswerAccepted',
  'protocol': 'ProtocolDescriptor',
  'scoped-query': 'ScopedQuery',
  'send-media-reply': 'SendMediaAction',
  'send-media': 'SendMediaAction',
  'send-reply': 'SendReplyAction',
  'send-text': 'SendTextAction',
  'stop-requested': 'StopRequested',
  'stop-run': 'StopRunAction',
  'topology-hint': 'TopologyChanged',
  'upload-headers': 'UploadHeaders',
};
Map<String, Object?> _sample(String name) =>
    _object(_fixtures[name]!['sample']);
void _reject(String contract, Map<String, Object?> value) => expect(
  () => parseHermesRelayV3Contract(contract, value),
  throwsA(isA<HermesRelayWireException>()),
);
void main() {
  const fixtureDirectory = 'relay/test/fixtures/app-contract';
  final entries = [
    ...Directory(fixtureDirectory).listSync(),
    ...Directory('$fixtureDirectory/connector-produced').listSync(),
  ];
  final files =
      entries
          .whereType<File>()
          .where(
            (f) =>
                f.uri.pathSegments.last.startsWith('v3-') &&
                f.path.endsWith('.json'),
          )
          .toList()
        ..sort((a, b) => a.path.compareTo(b.path));
  for (final file in files) {
    _fixtures[file.uri.pathSegments.last
        .substring(3)
        .replaceFirst('.json', '')] = _object(
      jsonDecode(file.readAsStringSync()),
    );
  }
  for (final entry in _fixtures.entries) {
    entry.value['contract'] =
        _contracts[entry.key] ??
        (throw StateError('unmapped_contract_fixture'));
  }
  test(
    'has the same shared corpus',
    () => expect(files.length, greaterThan(50)),
  );
  for (final entry in _fixtures.entries) {
    test('${entry.key}: round trip and strict value checks', () {
      final json = _sample(entry.key);
      final contract = entry.value['contract']! as String;
      expect(
        json.keys,
        unorderedEquals((entry.value['keys']! as List).cast<String>()),
      );
      expect(parseHermesRelayV3Contract(contract, json).toJson(), json);
      _reject(contract, {...json, 'unexpected': true});
      for (final key in json.keys) {
        final optional =
            ['missed', 'changed', 'mediaDispositions', 'limit'].contains(key) ||
            key == 'replyToMessageId' && contract == 'SendMediaAction' ||
            key == 'topologyRevision' &&
                contract == 'ConversationListQuery' &&
                json['after'] == 0;
        if (!optional) {
          _reject(contract, {...json}..remove(key));
        }
        _reject(contract, {...json, key: <String, Object?>{}});
        if ((key.endsWith('Id') &&
                ![
                  'gatewayId',
                  'promptId',
                  'optionId',
                  'replyToMessageId',
                  'messageId',
                  'promptMessageId',
                  'jobId',
                ].contains(key)) ||
            key.endsWith('Generation')) {
          _reject(contract, {...json, key: 'bad-uuid'});
        }
      }
      if (json.containsKey('protocolVersion')) {
        _reject(contract, {...json, 'protocolVersion': 2});
      }
    });
  }
  test(
    'rejects an extra key mutation',
    () => _reject('SendTextAction', {..._sample('send-text'), 'extra': true}),
  );
  test('validates an optional opaque turn ID in the nested active status', () {
    final frame = _sample('live-frame-with-turn-id');
    final event = _object(frame['event']);
    final turnId = event.remove('turnId');
    final omitted = {...frame, 'event': event};
    expect(HermesRelayV3LiveFrame.fromJson(omitted).toJson(), omitted);
    for (final value in [turnId, 'a' * 200, '🧵' * 100]) {
      final input = {
        ...frame,
        'event': {...event, 'turnId': value},
      };
      expect(HermesRelayV3LiveFrame.fromJson(input).toJson(), input);
    }
    for (final value in [
      null,
      '',
      7,
      '\ud800',
      '\udc00',
      'a' * 201,
      '${'🧵' * 100}a',
    ]) {
      _reject('LiveFrame', {
        ...frame,
        'event': {...event, 'turnId': value},
      });
    }
    _reject('LiveFrame', {
      ...frame,
      'event': {...event, 'turnId': turnId, 'unexpected': true},
    });
    _reject('LiveFrame', {...frame, 'turnId': turnId});
    for (final name in ['live-clear', 'live-reset', 'topology-hint']) {
      _reject('LiveFrame', {
        ...frame,
        'event': {..._sample(name), 'turnId': turnId},
      });
    }
  });
  test('encrypted live admission checks the same turn ID contract', () {
    final frame = _sample('live-frame-with-turn-id');
    final event = _object(frame['event']);
    void admit(Map<String, Object?> event) => validateHermesE2ePayload(
      {
        'kind': 'app_v3',
        'operation': 'live',
        'request_id': '01' * 16,
        'scope': null,
        'body': {...frame, 'event': event},
        'preview': null,
      },
      sender: 'connector',
      endpoint: 'endpoint',
      connector: 'connector',
      binding: 'gateway',
    );

    expect(() => admit(event), returnsNormally);
    expect(() => admit({...event}..remove('turnId')), returnsNormally);
    expect(
      () => admit({...event, 'turnId': null}),
      throwsA(
        isA<HermesRelayWireException>().having(
          (error) => error.failure,
          'failure',
          HermesRelayWireFailure.invalidShape,
        ),
      ),
    );
    expect(
      () => admit({...event, 'turnId': ''}),
      throwsA(
        isA<FormatException>().having(
          (error) => error.message,
          'message',
          'invalid_shape',
        ),
      ),
    );
    expect(
      () => admit({..._sample('live-reset'), 'turnId': event['turnId']}),
      throwsA(isA<HermesRelayWireException>()),
    );
  });
  test('counts title scalars, rejects 121 and malformed Unicode', () {
    final json = _sample('descriptor-thread');
    expect(
      HermesRelayV3ConversationDescriptor.fromJson({
        ...json,
        'title': '🧵' * 120,
      }).title!.runes.length,
      120,
    );
    _reject('ConversationDescriptor', {...json, 'title': '🧵' * 121});
    _reject('ConversationDescriptor', {...json, 'title': '\ud800'});
    _reject('PatchConversationRequest', {
      ..._sample('patch-request'),
      'title': 'x' * 121,
    });
  });
  test('rejects nested mismatches and false exact counts', () {
    final json = _sample('durable-event');
    _reject('DurableEvent', {
      ...json,
      'conversationId': '44444444-4444-4444-8444-444444444444',
    });
    _reject('DurableEvent', {
      ...json,
      'metadata': {..._object(json['metadata']), 'extra': true},
    });
    _reject('HistoryGap', {
      ..._sample('gap-complete'),
      'countsComplete': false,
    });
    _reject(
      'ConversationListQuery',
      _sample('list-query-next')..remove('topologyRevision'),
    );
    final media = _object(jsonDecode(jsonEncode(_sample('media-status'))));
    (media['sendIntent']! as Map)['conversationId'] =
        '44444444-4444-4444-8444-444444444444';
    _reject('MediaActionStatus', media);
    _reject('ConversationDescriptor', {
      ..._sample('descriptor-deleted'),
      'title': 'retained title',
    });
    _reject('ConversationDescriptor', {
      ..._sample('descriptor-deleted'),
      'jobId': 'retained-job',
    });
  });
  test('rejects unsafe revisions and null optional fields', () {
    for (final value in [-1, 0, 1.5, 9007199254740992]) {
      _reject('PatchConversationRequest', {
        ..._sample('patch-request'),
        'expectedRevision': value,
      });
    }
    _reject('SendMediaAction', {
      ..._sample('send-media'),
      'replyToMessageId': null,
    });
  });
  test('typed action constructors match the shared wire contract', () {
    final json = _sample('send-text');
    final action = HermesRelayV3SendTextAction(
      channelId: json['channelId']! as String,
      conversationId: json['conversationId']! as String,
      clientMessageId: json['clientMessageId']! as String,
      text: json['text']! as String,
    );
    expect(action.toJson(), json);
    final media = _sample('send-media');
    expect(
      HermesRelayV3SendMediaAction(
        channelId: media['channelId']! as String,
        conversationId: media['conversationId']! as String,
        clientMessageId: media['clientMessageId']! as String,
        mediaActionId: media['mediaActionId']! as String,
        mediaId: media['mediaId']! as String,
        mediaKind: media['mediaKind']! as String,
        caption: media['caption']! as String,
      ).toJson(),
      media,
    );
    expect(
      () => HermesRelayV3SendTextAction(
        channelId: 'bad-uuid',
        conversationId: json['conversationId']! as String,
        clientMessageId: json['clientMessageId']! as String,
        text: 'Hello',
      ),
      throwsA(isA<HermesRelayWireException>()),
    );
  });
  test('wire objects own immutable deep copies', () {
    final json = _sample('durable-event');
    final parsed = HermesRelayV3DurableEvent.fromJson(json);
    final before = parsed.toJson();
    (json['conversation']! as Map)['title'] = 'changed';
    final output = parsed.toJson();
    (output['conversation']! as Map)['title'] = 'changed';
    expect(parsed.toJson(), before);
    expect(() => parsed.metadata['extra'] = true, throwsUnsupportedError);
  });
}
