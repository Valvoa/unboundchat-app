// SPDX-License-Identifier: MIT
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/hermes/hermes_relay_capabilities.dart';
import 'package:unboundchat/services/hermes/hermes_relay_client.dart';
import 'package:unboundchat/services/hermes/hermes_relay_media.dart';
import 'package:unboundchat/services/hermes/hermes_relay_protocol.dart';
import 'package:unboundchat/services/hermes/hermes_relay_wire.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';

import '../../../helpers/hermes_submission_fixture.dart';

const _deviceId = '11111111-1111-4111-8111-111111111111';
const _channelId = '44444444-4444-4444-8444-444444444444';
const _generation = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';

// V3's required thread feature must never enter a negotiated V2 request.
final _v2SupportedCapabilities = hermesRelaySupportedCapabilities
    .where((c) => c != HermesRelayProtocolCapability.conversationThreads)
    .toSet();

void main() {
  // Legacy fixtures have no paired gateways in the protected mode store.
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  test('old relay descriptor requests exactly the old optional list', () async {
    const oldOptionalNames = [
      'interactive_prompts',
      'linked_threads',
      'live_stop',
      'long_text',
      'reaction_snapshots',
      'reply_references',
      'rich_text_events',
      'transient_status',
    ];
    final protocol = HermesRelayProtocolDescriptor.fromJson({
      'protocolVersion': 2,
      'capabilities': [
        'typed_text_actions',
        'typed_text_events',
        'history_gaps',
        ...oldOptionalNames,
      ],
      'actions': ['send_text', 'send_reply', 'answer_prompt', 'stop_run'],
      'eventTypes': ['message_created', 'message_edited'],
    });
    final adapter = _CapabilityAdapter(
      responseOverride: (_) => {
        'protocolVersion': 2,
        'deviceId': _deviceId,
        'deviceGeneration': _generation,
        'capabilityRevision': 5,
        'capabilities': oldOptionalNames,
        'changed': true,
      },
    );
    final dio = Dio()..httpClientAdapter = adapter;
    addTearDown(() => dio.close(force: true));
    final client = HermesRelayClient(
      baseUri: Uri.parse('https://relay.example.test/base/'),
      dio: dio,
      auth: _FreshAuth(),
    );
    final desired = hermesDesiredOptionalCapabilities(protocol);
    expect(desired.map((capability) => capability.wireName), oldOptionalNames);
    await client.putCapabilityProfile(
      gatewayId: 'gateway-one',
      mutation: _profileMutation(capabilities: desired),
      protocol: protocol,
    );
    final request = adapter.requests.single;
    expect(request.method, 'PUT');
    expect(request.data, {
      'deviceGeneration': _generation,
      'expectedRevision': 4,
      'capabilities': oldOptionalNames,
    });
    expect(
      request.uri.toString(),
      'https://relay.example.test/base/v1/relay/gateways/gateway-one/'
      'devices/$_deviceId/capability-profile?protocolVersion=2&'
      'accept=typed_text_actions%2Ctyped_text_events%2Chistory_gaps%2C'
      'interactive_prompts%2Clinked_threads%2Clive_stop%2Clong_text%2C'
      'reaction_snapshots%2Creply_references%2Crich_text_events%2Ctransient_status',
    );
  });

  test('stock text without profile omits every profile key', () async {
    final prepared = await prepareHermesSubmission('gateway-one', _channelId);
    final adapter = _CapabilityAdapter();
    final dio = Dio()..httpClientAdapter = adapter;
    final client = HermesRelayClient(
      baseUri: Uri.parse('https://relay.example.test'),
      dio: dio,
      auth: _FreshAuth(),
    );
    addTearDown(() => dio.close(force: true));
    await prepared.owner.dispatch(
      () => client.submitAction(
        gatewayId: 'gateway-one',
        protocol: _richProtocol(),
        action: const HermesRelaySendTextAction(
          channelId: _channelId,
          clientMessageId: 'client-one',
          text: 'stock',
        ),
      ),
    );
    expect(adapter.requests, hasLength(1));
    expect(
      adapter.requests.single.uri.queryParameters.keys,
      unorderedEquals(['protocolVersion', 'accept']),
    );
    expectHermesContentWithoutBinding(adapter.requests);
    await expectLater(
      prepared.owner.dispatch(
        () => client.submitAction(
          gatewayId: 'gateway-one',
          deviceId: _deviceId,
          protocol: _richProtocol(),
          action: const HermesRelaySendTextAction(
            channelId: _channelId,
            clientMessageId: 'client-one',
            text: 'stock',
          ),
        ),
      ),
      throwsA(isA<HermesRelayWireException>()),
    );
    expect(adapter.requests, hasLength(1));
  });

  test(
    'stock gateway text reply media and prompt use only profiled actions',
    () async {
      final prepared = await prepareHermesSubmission(
        'gateway-one',
        _channelId,
        deviceId: _deviceId,
        deviceGeneration: _generation,
      );
      final adapter = _CapabilityAdapter(
        responseOverride: (request) {
          expect(request.method, 'POST');
          expect(
            request.uri.path,
            '/base/v1/relay/gateways/gateway-one/actions',
          );
          final body = request.data as Map;
          if (body['type'] == 'answer_prompt') return _answerResult();
          return {
            'protocolVersion': 2,
            'type': 'message_accepted',
            'gatewayId': 'gateway-one',
            'channelId': _channelId,
            'messageId': body['clientMessageId'],
            'bufferId': 'buffer-one',
            'eventId': 'event-one',
            'sequence': 8,
          };
        },
      );
      final dio = Dio()..httpClientAdapter = adapter;
      // Upgraded sessions must discard obsolete caller defaults too.
      dio.options.headers['x-unbound-transfer-binding'] = 'obsolete';
      final client = HermesRelayClient(
        baseUri: Uri.parse('https://relay.example.test/base/'),
        dio: dio,
        auth: _FreshAuth(),
      );
      addTearDown(() => dio.close(force: true));
      final protocol = HermesRelayProtocolDescriptor.fromJson({
        'protocolVersion': 2,
        'capabilities': [
          for (final value in HermesRelayProtocolCapability.values)
            value.wireName,
        ],
        'actions': [
          'send_text',
          'send_reply',
          'send_media',
          'answer_prompt',
          'stop_run',
        ],
        'eventTypes': ['message_created', 'message_edited'],
      }, acceptedCapabilities: HermesRelayProtocolCapability.values.toSet());
      await prepared.owner.dispatch(
        () => client.submitAction(
          gatewayId: 'gateway-one',
          deviceId: _deviceId,
          deviceGeneration: _generation,
          capabilityRevision: 5,
          protocol: protocol,
          action: const HermesRelaySendTextAction(
            channelId: _channelId,
            clientMessageId: 'text-id',
            text: 'Text',
          ),
        ),
      );
      await prepared.owner.dispatch(
        () => client.submitReply(
          gatewayId: 'gateway-one',
          deviceId: _deviceId,
          deviceGeneration: _generation,
          capabilityRevision: 5,
          protocol: protocol,
          action: const HermesRelaySendReplyAction(
            channelId: _channelId,
            clientMessageId: 'reply-id',
            replyToMessageId: 'parent',
            text: 'Reply',
          ),
        ),
      );
      final media = HermesRelayMediaSendIntent.fromJson({
        'type': 'send_media',
        'channelId': _channelId,
        'clientMessageId': _deviceId,
        'mediaActionId': _deviceId,
        'mediaId': _deviceId,
        'mediaKind': 'document',
        'caption': 'Media',
      });
      await prepared.owner.dispatch(
        () => client.media.send(
          HermesRelayMediaRequest(
            gatewayId: 'gateway-one',
            deviceId: _deviceId,
            deviceGeneration: _generation,
            capabilityRevision: 5,
            protocol: protocol,
          ),
          media,
        ),
      );
      await prepared.owner.dispatch(
        () => client.answerPrompt(
          gatewayId: 'gateway-one',
          deviceId: _deviceId,
          deviceGeneration: _generation,
          capabilityRevision: 5,
          protocol: protocol,
          action: const HermesRelayAnswerPromptAction(
            channelId: _channelId,
            answerId: '22222222-2222-4222-8222-222222222222',
            promptMessageId: 'prompt-message',
            promptId: 'abcdef.12345678',
            optionId: 'once',
          ),
        ),
      );
      expect(adapter.requests, hasLength(4));
      expect(adapter.requests.map((r) => r.data), [
        {
          'type': 'send_text',
          'channelId': _channelId,
          'clientMessageId': 'text-id',
          'text': 'Text',
        },
        {
          'type': 'send_reply',
          'channelId': _channelId,
          'clientMessageId': 'reply-id',
          'replyToMessageId': 'parent',
          'text': 'Reply',
        },
        {
          'type': 'send_media',
          'channelId': _channelId,
          'clientMessageId': _deviceId,
          'mediaActionId': _deviceId,
          'mediaId': _deviceId,
          'mediaKind': 'document',
          'caption': 'Media',
        },
        {
          'type': 'answer_prompt',
          'channelId': _channelId,
          'answerId': '22222222-2222-4222-8222-222222222222',
          'promptMessageId': 'prompt-message',
          'promptId': 'abcdef.12345678',
          'optionId': 'once',
        },
      ]);
      for (final request in adapter.requests) {
        expect(request.uri.queryParameters, {
          'protocolVersion': '2',
          'accept': HermesRelayProtocolCapability.values
              .where(
                (c) => c != HermesRelayProtocolCapability.conversationThreads,
              )
              .map((c) => c.wireName)
              .join(','),
          'deviceId': _deviceId,
          'deviceGeneration': _generation,
          'capabilityRevision': '5',
        });
      }
      expectHermesContentWithoutBinding(
        adapter.requests,
        expectedAuthorization: 'Bearer fresh-token',
      );
    },
  );

  test('profile parser accepts only the exact sorted optional set', () {
    final profile = HermesRelayCapabilityProfile.fromJson(
      _profileJson(revision: 3),
    );
    expect(profile.deviceId, _deviceId);
    expect(profile.deviceGeneration, _generation);
    expect(profile.capabilityRevision, 3);
    expect(profile.capabilities, hermesRelayDesiredOptionalCapabilityOrder);

    for (final malformed in <Map<String, Object?>>[
      _profileJson(revision: 3)..['extra'] = true,
      _profileJson(revision: 3)
        ..['capabilities'] = ['reply_references', 'reaction_snapshots'],
      _profileJson(revision: 3)
        ..['capabilities'] = ['reaction_snapshots', 'reaction_snapshots'],
      _profileJson(revision: 3)..['capabilities'] = ['future_capability'],
      _profileJson(revision: 9007199254740992),
    ]) {
      expect(
        () => HermesRelayCapabilityProfile.fromJson(malformed),
        throwsA(isA<HermesRelayWireException>()),
      );
    }
  });

  test('media profiles are known without changing default choices', () {
    final profile = HermesRelayCapabilityProfile.fromJson(
      _profileJson(
        revision: 7,
        capabilities: const [
          HermesRelayProtocolCapability.privateMedia,
          HermesRelayProtocolCapability.replyReferences,
        ],
      ),
    );
    expect(profile.capabilities, [
      HermesRelayProtocolCapability.privateMedia,
      HermesRelayProtocolCapability.replyReferences,
    ]);
    expect(
      hermesRelaySupportedCapabilities,
      isNot(contains(HermesRelayProtocolCapability.privateMedia)),
    );
    expect(
      hermesRelayDesiredOptionalCapabilityOrder,
      isNot(contains(HermesRelayProtocolCapability.privateMedia)),
    );
    expect(
      hermesDesiredOptionalCapabilities(_richProtocol()),
      isNot(contains(HermesRelayProtocolCapability.privateMedia)),
    );
    expect(
      profile.effectiveCapabilities(_richProtocol()),
      isNot(contains(HermesRelayProtocolCapability.privateMedia)),
    );
    expect(
      () => validateHermesCapabilityProfileIdentity(
        profile: profile,
        expectedDeviceId: _deviceId,
        expectedDeviceGeneration: _generation,
        protocol: _richProtocol(),
      ),
      throwsA(isA<HermesRelayWireException>()),
    );
    final mediaProtocol = HermesRelayProtocolDescriptor.fromJson(
      {
        'protocolVersion': 2,
        'capabilities': [
          ...hermesRelaySupportedCapabilities.map((c) => c.wireName),
          'private_media',
        ],
        'actions': [
          'send_text',
          'send_reply',
          'answer_prompt',
          'stop_run',
          'send_media',
        ],
        'eventTypes': ['message_created', 'message_edited'],
      },
      acceptedCapabilities: {
        ...hermesRelaySupportedCapabilities,
        HermesRelayProtocolCapability.privateMedia,
      },
    );
    validateHermesCapabilityProfileIdentity(
      profile: profile,
      expectedDeviceId: _deviceId,
      expectedDeviceGeneration: _generation,
      protocol: mediaProtocol,
    );
    expect(
      profile.effectiveCapabilities(mediaProtocol),
      contains(HermesRelayProtocolCapability.privateMedia),
    );
    expect(
      hermesDesiredOptionalCapabilities(mediaProtocol),
      isNot(contains(HermesRelayProtocolCapability.privateMedia)),
    );
  });

  test('media profiles retain strict shape and value checks', () {
    final valid = _profileJson(
      revision: 7,
      capabilities: const [HermesRelayProtocolCapability.privateMedia],
    );
    for (final patch in <Map<String, Object?>>[
      {
        'capabilities': ['private_media', 'private_media'],
      },
      {
        'capabilities': ['reply_references', 'private_media'],
      },
      {
        'capabilities': ['private_media', 'unknown'],
      },
      {
        'capabilities': ['private_media', 7],
      },
      {'capabilities': 'private_media'},
      {
        'capabilities': ['Private_media'],
      },
      {'protocolVersion': 2.0},
      {'deviceGeneration': 'invalid'},
      {'capabilityRevision': -1},
      {'capabilityRevision': 7.0},
      {'extra': true},
    ]) {
      expect(
        () => HermesRelayCapabilityProfile.fromJson({...valid, ...patch}),
        throwsA(isA<HermesRelayWireException>()),
      );
    }
    expect(
      () =>
          HermesRelayCapabilityProfile.fromJson({...valid}..remove('deviceId')),
      throwsA(isA<HermesRelayWireException>()),
    );
  });

  test('explicit media discovery still requires its send action', () {
    expect(
      () => HermesRelayProtocolDescriptor.fromJson(
        {
          'protocolVersion': 2,
          'capabilities': [
            ...hermesRelayRequiredBaseCapabilities.map((c) => c.wireName),
            'private_media',
          ],
          'actions': ['send_text'],
          'eventTypes': ['message_created', 'message_edited'],
        },
        acceptedCapabilities: {
          ...hermesRelaySupportedCapabilities,
          HermesRelayProtocolCapability.privateMedia,
        },
      ),
      throwsA(isA<HermesRelayWireException>()),
    );
  });

  test('default discovery never offers private media', () async {
    final adapter = _CapabilityAdapter(
      responseOverride: (_) => {
        'protocolVersion': 2,
        'capabilities': [
          ...hermesRelaySupportedCapabilities.map((c) => c.wireName),
          'private_media',
        ],
        'actions': [
          'send_text',
          'send_reply',
          'answer_prompt',
          'stop_run',
          'send_media',
        ],
        'eventTypes': ['message_created', 'message_edited'],
      },
    );
    final client = HermesRelayClient(
      baseUri: Uri.parse('https://relay.example.test'),
      dio: Dio()..httpClientAdapter = adapter,
      auth: _FreshAuth(),
    );
    final protocol = await client.discoverProtocol();
    expect(protocol.capabilities, _v2SupportedCapabilities);
    expect(
      adapter.requests.single.uri.queryParameters['accept']!.split(','),
      isNot(contains('private_media')),
    );
  });

  test(
    'mismatched rich result fails before post-response ownership check',
    () async {
      final adapter = _CapabilityAdapter(
        profileDeviceId: '22222222-2222-4222-8222-222222222222',
      );
      final auth = _PostResponseOwnershipAuth();
      final client = HermesRelayClient(
        baseUri: Uri.parse('https://relay.example.test'),
        dio: Dio()..httpClientAdapter = adapter,
        auth: auth,
      );

      await expectLater(
        client.getCapabilityProfile(
          gatewayId: 'gateway-one',
          deviceId: _deviceId,
          deviceGeneration: _generation,
          protocol: _richProtocol(),
        ),
        throwsA(isA<HermesRelayWireException>()),
      );
      expect(auth.verifyCount, 2);
      expect(adapter.requests, hasLength(1));
    },
  );

  test('profile PUT validates its exact CAS result before ownership', () async {
    final malformedResults = <Map<String, Object?>>[
      {..._profileJson(revision: 5), 'changed': false},
      {..._profileJson(revision: 4), 'changed': true},
      {
        ..._profileJson(revision: 5),
        'capabilities': ['reply_references'],
        'changed': true,
      },
      {
        ..._profileJson(
          revision: 5,
          deviceId: '22222222-2222-4222-8222-222222222222',
        ),
        'changed': true,
      },
    ];
    for (final malformed in malformedResults) {
      final adapter = _CapabilityAdapter(responseOverride: (_) => malformed);
      final auth = _PostResponseOwnershipAuth();
      final client = HermesRelayClient(
        baseUri: Uri.parse('https://relay.example.test'),
        dio: Dio()..httpClientAdapter = adapter,
        auth: auth,
      );

      await expectLater(
        client.putCapabilityProfile(
          gatewayId: 'gateway-one',
          mutation: _profileMutation(),
          protocol: _richProtocol(),
        ),
        throwsA(isA<HermesRelayWireException>()),
      );
      expect(auth.verifyCount, 2);
      expect(adapter.requests, hasLength(1));
    }
  });

  test('matching profile PUT remains known after ownership loss', () async {
    final adapter = _CapabilityAdapter();
    final client = HermesRelayClient(
      baseUri: Uri.parse('https://relay.example.test'),
      dio: Dio()..httpClientAdapter = adapter,
      auth: _PostResponseOwnershipAuth(),
    );

    try {
      await client.putCapabilityProfile(
        gatewayId: 'gateway-one',
        mutation: _profileMutation(),
        protocol: _richProtocol(),
      );
      fail('ownership loss should expose a validated result');
    } on HermesRelayRichResponseWithoutIdentity<
      HermesRelayCapabilityProfileUpdate
    > catch (error) {
      expect(error.result.changed, isTrue);
      expect(error.result.profile.deviceId, _deviceId);
      expect(error.result.profile.deviceGeneration, _generation);
      expect(error.result.profile.capabilityRevision, 5);
      expect(
        () => error.result.profile.capabilities.add(
          HermesRelayProtocolCapability.replyReferences,
        ),
        throwsUnsupportedError,
      );
    }
  });

  test('matching reply remains known after ownership loss', () async {
    final reviewed = await prepareHermesSubmission(
      'gateway-one',
      _channelId,
      deviceId: _deviceId,
      deviceGeneration: _generation,
    );
    final adapter = _CapabilityAdapter();
    final client = HermesRelayClient(
      baseUri: Uri.parse('https://relay.example.test'),
      dio: Dio()..httpClientAdapter = adapter,
      auth: _PostResponseOwnershipAuth(),
    );
    const action = HermesRelaySendReplyAction(
      channelId: _channelId,
      clientMessageId: 'client-one',
      replyToMessageId: 'relay-target',
      text: 'reply text',
    );

    try {
      await reviewed.owner.dispatch(
        () => client.submitReply(
          gatewayId: 'gateway-one',
          deviceId: _deviceId,
          deviceGeneration: _generation,
          capabilityRevision: 5,
          protocol: _richProtocol(),
          action: action,
        ),
      );
      fail('ownership loss should expose a validated result');
    } on HermesRelayRichResponseWithoutIdentity<
      HermesRelayMessageAccepted
    > catch (error) {
      expect(error.result.gatewayId, 'gateway-one');
      expect(error.result.channelId, action.channelId);
      expect(error.result.messageId, action.clientMessageId);
    }
    expectHermesContentWithoutBinding(
      adapter.requests,
      expectedAuthorization: 'Bearer fresh-token',
    );
  });

  test('answer and Stop use exact admitted action bodies', () async {
    final reviewed = await prepareHermesSubmission(
      'gateway-one',
      _channelId,
      deviceId: _deviceId,
      deviceGeneration: _generation,
    );
    final adapter = _CapabilityAdapter(
      responseOverride: (request) {
        final data = request.data as Map<String, Object?>;
        if (data['type'] == 'answer_prompt') {
          return _answerResult();
        }
        return _stopResult();
      },
    );
    final client = HermesRelayClient(
      baseUri: Uri.parse('https://relay.example.test'),
      dio: Dio()..httpClientAdapter = adapter,
      auth: _FreshAuth(),
    );
    const answer = HermesRelayAnswerPromptAction(
      channelId: _channelId,
      answerId: '22222222-2222-4222-8222-222222222222',
      promptMessageId: 'prompt-message',
      promptId: 'abcdef.12345678',
      optionId: 'once',
    );
    const stop = HermesRelayStopRunAction(
      channelId: _channelId,
      clientActionId: '33333333-3333-4333-8333-333333333333',
    );

    await reviewed.owner.dispatch(
      () => client.answerPrompt(
        gatewayId: 'gateway-one',
        deviceId: _deviceId,
        deviceGeneration: _generation,
        capabilityRevision: 5,
        protocol: _richProtocol(),
        action: answer,
      ),
    );
    await client.requestLiveStop(
      gatewayId: 'gateway-one',
      deviceId: _deviceId,
      deviceGeneration: _generation,
      capabilityRevision: 5,
      protocol: _richProtocol(),
      action: stop,
    );

    expect(adapter.requests, hasLength(2));
    expect(adapter.requests[0].data, {
      'type': 'answer_prompt',
      'channelId': _channelId,
      'answerId': answer.answerId,
      'promptMessageId': 'prompt-message',
      'promptId': 'abcdef.12345678',
      'optionId': 'once',
    });
    expect(adapter.requests[1].data, {
      'type': 'stop_run',
      'channelId': _channelId,
      'clientActionId': stop.clientActionId,
    });
    for (final request in adapter.requests) {
      expect(request.uri.queryParameters['deviceId'], _deviceId);
      expect(request.uri.queryParameters['deviceGeneration'], _generation);
      expect(request.uri.queryParameters['capabilityRevision'], '5');
    }
    expectHermesContentWithoutBinding(
      adapter.requests,
      expectedAuthorization: 'Bearer fresh-token',
    );
    expect(adapter.requests[1].headers['x-unbound-transfer-binding'], isNull);
  });

  test(
    'validated control responses survive post-response ownership loss',
    () async {
      final reviewed = await prepareHermesSubmission(
        'gateway-one',
        _channelId,
        deviceId: _deviceId,
        deviceGeneration: _generation,
      );
      final answerAdapter = _CapabilityAdapter(
        responseOverride: (_) => _answerResult(),
      );
      final answerClient = HermesRelayClient(
        baseUri: Uri.parse('https://relay.example.test'),
        dio: Dio()..httpClientAdapter = answerAdapter,
        auth: _PostResponseOwnershipAuth(),
      );
      await expectLater(
        reviewed.owner.dispatch(
          () => answerClient.answerPrompt(
            gatewayId: 'gateway-one',
            deviceId: _deviceId,
            deviceGeneration: _generation,
            capabilityRevision: 5,
            protocol: _richProtocol(),
            action: const HermesRelayAnswerPromptAction(
              channelId: _channelId,
              answerId: '22222222-2222-4222-8222-222222222222',
              promptMessageId: 'prompt-message',
              promptId: 'abcdef.12345678',
              optionId: 'once',
            ),
          ),
        ),
        throwsA(
          isA<
            HermesRelayRichResponseWithoutIdentity<
              HermesRelayPromptAnswerAccepted
            >
          >(),
        ),
      );
      expectHermesContentWithoutBinding(
        answerAdapter.requests,
        expectedAuthorization: 'Bearer fresh-token',
      );
      final stopAdapter = _CapabilityAdapter(
        responseOverride: (_) => _stopResult(),
      );
      final stopClient = HermesRelayClient(
        baseUri: Uri.parse('https://relay.example.test'),
        dio: Dio()..httpClientAdapter = stopAdapter,
        auth: _PostResponseOwnershipAuth(),
      );
      await expectLater(
        stopClient.requestLiveStop(
          gatewayId: 'gateway-one',
          deviceId: _deviceId,
          deviceGeneration: _generation,
          capabilityRevision: 5,
          protocol: _richProtocol(),
          action: const HermesRelayStopRunAction(
            channelId: _channelId,
            clientActionId: '33333333-3333-4333-8333-333333333333',
          ),
        ),
        throwsA(
          isA<
            HermesRelayRichResponseWithoutIdentity<HermesRelayStopRequested>
          >(),
        ),
      );
      expect(
        stopAdapter.requests.single.headers['x-unbound-transfer-binding'],
        isNull,
      );
    },
  );

  test(
    'control response identity is validated before ownership publication',
    () async {
      final reviewed = await prepareHermesSubmission(
        'gateway-one',
        _channelId,
        deviceId: _deviceId,
        deviceGeneration: _generation,
      );
      final auth = _PostResponseOwnershipAuth();
      final adapter = _CapabilityAdapter(
        responseOverride: (_) =>
            _answerResult()
              ..['answerId'] = '33333333-3333-4333-8333-333333333333',
      );
      final client = HermesRelayClient(
        baseUri: Uri.parse('https://relay.example.test'),
        dio: Dio()..httpClientAdapter = adapter,
        auth: auth,
      );
      await expectLater(
        reviewed.owner.dispatch(
          () => client.answerPrompt(
            gatewayId: 'gateway-one',
            deviceId: _deviceId,
            deviceGeneration: _generation,
            capabilityRevision: 5,
            protocol: _richProtocol(),
            action: const HermesRelayAnswerPromptAction(
              channelId: _channelId,
              answerId: '22222222-2222-4222-8222-222222222222',
              promptMessageId: 'prompt-message',
              promptId: 'abcdef.12345678',
              optionId: 'once',
            ),
          ),
        ),
        throwsA(isA<HermesRelayWireException>()),
      );
      expect(auth.verifyCount, 2);
      expectHermesContentWithoutBinding(
        adapter.requests,
        expectedAuthorization: 'Bearer fresh-token',
      );
    },
  );

  test('mismatched reply fails before post-response ownership check', () async {
    final reviewed = await prepareHermesSubmission(
      'gateway-one',
      _channelId,
      deviceId: _deviceId,
      deviceGeneration: _generation,
    );
    final adapter = _CapabilityAdapter(
      responseOverride: (_) => {
        'protocolVersion': 2,
        'type': 'message_accepted',
        'gatewayId': 'wrong-gateway',
        'channelId': _channelId,
        'messageId': 'client-one',
        'bufferId': 'buffer-one',
        'eventId': 'event-one',
        'sequence': 8,
      },
    );
    final auth = _PostResponseOwnershipAuth();
    final client = HermesRelayClient(
      baseUri: Uri.parse('https://relay.example.test'),
      dio: Dio()..httpClientAdapter = adapter,
      auth: auth,
    );

    await expectLater(
      reviewed.owner.dispatch(
        () => client.submitReply(
          gatewayId: 'gateway-one',
          deviceId: _deviceId,
          deviceGeneration: _generation,
          capabilityRevision: 5,
          protocol: _richProtocol(),
          action: const HermesRelaySendReplyAction(
            channelId: _channelId,
            clientMessageId: 'client-one',
            replyToMessageId: 'relay-target',
            text: 'reply text',
          ),
        ),
      ),
      throwsA(isA<HermesRelayWireException>()),
    );
    expect(auth.verifyCount, 2);
    expectHermesContentWithoutBinding(
      adapter.requests,
      expectedAuthorization: 'Bearer fresh-token',
    );
  });

  test('reply with no bearer fails before HTTP', () async {
    final adapter = _CapabilityAdapter();
    final client = HermesRelayClient(
      baseUri: Uri.parse('https://relay.example.test'),
      dio: Dio()..httpClientAdapter = adapter,
      auth: _MissingBearerAuth(),
    );

    await expectLater(
      client.submitReply(
        gatewayId: 'gateway-one',
        deviceId: _deviceId,
        deviceGeneration: _generation,
        capabilityRevision: 5,
        protocol: _richProtocol(),
        action: const HermesRelaySendReplyAction(
          channelId: _channelId,
          clientMessageId: 'client-one',
          replyToMessageId: 'relay-target',
          text: 'reply text',
        ),
      ),
      throwsA(
        isA<HermesRelayTransportException>()
            .having(
              (error) => error.failure,
              'failure',
              HermesRelayTransportFailure.unauthenticated,
            )
            .having((error) => error.statusCode, 'statusCode', isNull),
      ),
    );
    expect(adapter.requests, isEmpty);
  });

  test('rich profile GET uses the exact negotiated query', () async {
    final adapter = _CapabilityAdapter();
    final client = HermesRelayClient(
      baseUri: Uri.parse('https://relay.example.test/base/'),
      dio: Dio()..httpClientAdapter = adapter,
      auth: _FreshAuth(),
    );

    await client.getCapabilityProfile(
      gatewayId: 'gateway /one',
      deviceId: _deviceId,
      deviceGeneration: _generation,
      protocol: _richProtocol(),
    );

    final request = adapter.requests.single;
    expect(request.method, 'GET');
    expect(
      request.uri.path,
      '/base/v1/relay/gateways/gateway%20%2Fone/devices/'
      '11111111-1111-4111-8111-111111111111/capability-profile',
    );
    expect(request.uri.queryParameters.keys.toSet(), {
      'protocolVersion',
      'accept',
      'deviceGeneration',
    });
    expect(request.uri.queryParameters['protocolVersion'], '2');
    expect(request.uri.queryParameters['deviceGeneration'], _generation);
    expect(
      request.uri.queryParameters['accept'],
      _v2SupportedCapabilities
          .map((capability) => capability.wireName)
          .join(','),
    );
  });

  test('profile CAS, reply, paging, and live use exact rich fences', () async {
    final reviewed = await prepareHermesSubmission(
      'gateway-one',
      _channelId,
      deviceId: _deviceId,
      deviceGeneration: _generation,
    );
    final adapter = _CapabilityAdapter();
    final connector = _CapabilitySocketConnector();
    final client = HermesRelayClient(
      baseUri: Uri.parse('https://relay.example.test/base/'),
      dio: Dio()..httpClientAdapter = adapter,
      auth: _FreshAuth(),
      socketConnector: connector,
    );
    final protocol = _richProtocol();
    final capabilities = hermesDesiredOptionalCapabilities(protocol);
    final update = await client.putCapabilityProfile(
      gatewayId: 'gateway-one',
      mutation: _profileMutation(capabilities: capabilities),
      protocol: protocol,
    );
    expect(update.changed, isTrue);
    expect(update.profile.capabilityRevision, 5);

    const action = HermesRelaySendReplyAction(
      channelId: _channelId,
      clientMessageId: 'client-one',
      replyToMessageId: 'relay-target',
      text: 'reply text',
    );
    final accepted = await reviewed.owner.dispatch(
      () => client.submitReply(
        gatewayId: 'gateway-one',
        deviceId: _deviceId,
        deviceGeneration: _generation,
        capabilityRevision: 5,
        protocol: protocol,
        action: action,
      ),
    );
    expect(accepted.messageId, action.clientMessageId);
    final effective = update.profile.effectiveCapabilities(protocol);
    final page = await client.pageRichEventsV2(
      gatewayId: 'gateway-one',
      deviceId: _deviceId,
      deviceGeneration: _generation,
      capabilityRevision: 5,
      effectiveCapabilities: effective,
      afterCursor: 7,
      protocol: protocol,
    );
    expect(page.nextCursor, 7);
    await client.openRichLive(
      gatewayId: 'gateway-one',
      deviceId: _deviceId,
      deviceGeneration: _generation,
      capabilityRevision: 5,
      protocol: protocol,
    );

    expect(adapter.requests.map((request) => request.method), [
      'PUT',
      'POST',
      'GET',
    ]);
    expect(adapter.requests.map((request) => request.uri.path), [
      '/base/v1/relay/gateways/gateway-one/devices/$_deviceId/capability-profile',
      '/base/v1/relay/gateways/gateway-one/actions',
      '/base/v1/relay/gateways/gateway-one/events',
    ]);
    expect(adapter.requests[0].data, {
      'deviceGeneration': _generation,
      'expectedRevision': 4,
      'capabilities': [
        'interactive_prompts',
        'linked_threads',
        'live_stop',
        'long_text',
        'reaction_snapshots',
        'reply_references',
        'rich_text_events',
        'transient_status',
        'ui_blocks_v1',
        'ui_blocks_v2',
        'ui_blocks_v3',
      ],
    });
    expect(adapter.requests[1].data, {
      'type': 'send_reply',
      'channelId': _channelId,
      'clientMessageId': 'client-one',
      'replyToMessageId': 'relay-target',
      'text': 'reply text',
    });
    expect(
      adapter.requests[1].uri.queryParameters,
      containsPair('capabilityRevision', '5'),
    );
    expect(adapter.requests[2].uri.queryParameters, containsPair('after', '7'));
    expect(
      adapter.requests[2].uri.queryParameters,
      containsPair('capabilityRevision', '5'),
    );
    expect(
      connector.uri.toString(),
      'wss://relay.example.test/base/v1/relay/gateways/gateway-one/live?'
      'protocolVersion=2&accept=typed_text_actions%2Ctyped_text_events%2C'
      'history_gaps%2Chistory_gap_counts%2Cinteractive_prompts%2Clinked_threads%2Clive_stop%2C'
      'long_text%2C'
      'reaction_snapshots%2Creply_references%2Crich_text_events%2C'
      'transient_status%2Cui_blocks_v1%2Cui_blocks_v2%2Cui_blocks_v3&deviceId=$_deviceId&'
      'deviceGeneration=$_generation&capabilityRevision=5',
    );
    expectHermesContentWithoutBinding(
      adapter.requests,
      expectedAuthorization: 'Bearer fresh-token',
    );
  });
}

HermesRelayProtocolDescriptor _richProtocol() =>
    HermesRelayProtocolDescriptor.fromJson({
      'protocolVersion': 2,
      'capabilities': [
        for (final capability in HermesRelayProtocolCapability.values)
          capability.wireName,
      ],
      'actions': ['send_text', 'send_reply', 'answer_prompt', 'stop_run'],
      'eventTypes': ['message_created', 'message_edited'],
    });

Map<String, Object?> _profileJson({
  required int revision,
  String deviceId = _deviceId,
  String deviceGeneration = _generation,
  List<HermesRelayProtocolCapability> capabilities =
      hermesRelayDesiredOptionalCapabilityOrder,
}) => {
  'protocolVersion': 2,
  'deviceId': deviceId,
  'deviceGeneration': deviceGeneration,
  'capabilityRevision': revision,
  'capabilities': [for (final capability in capabilities) capability.wireName],
};

Map<String, Object?> _answerResult() => {
  'protocolVersion': 2,
  'type': 'prompt_answer_accepted',
  'gatewayId': 'gateway-one',
  'channelId': _channelId,
  'promptMessageId': 'prompt-message',
  'promptId': 'abcdef.12345678',
  'answerId': '22222222-2222-4222-8222-222222222222',
  'optionId': 'once',
  'state': 'submitted',
  'bufferId': 'buffer-one',
  'eventId': 'event-one',
  'sequence': 8,
};

Map<String, Object?> _stopResult() => {
  'protocolVersion': 2,
  'type': 'stop_requested',
  'gatewayId': 'gateway-one',
  'channelId': _channelId,
  'clientActionId': '33333333-3333-4333-8333-333333333333',
  'state': 'requested',
};

HermesRelayCapabilityProfileMutation _profileMutation({
  List<HermesRelayProtocolCapability> capabilities =
      hermesRelayDesiredOptionalCapabilityOrder,
}) => HermesRelayCapabilityProfileMutation(
  currentProfile: HermesRelayCapabilityProfile.fromJson(
    _profileJson(revision: 4, capabilities: const []),
  ),
  capabilities: capabilities,
);

final class _CapabilityAdapter implements HttpClientAdapter {
  _CapabilityAdapter({this.profileDeviceId = _deviceId, this.responseOverride});

  final String profileDeviceId;
  final Object Function(RequestOptions request)? responseOverride;
  final requests = <RequestOptions>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options);
    final path = options.uri.path;
    Object body;
    if (responseOverride != null) {
      body = responseOverride!(options);
    } else if (path.endsWith('/events')) {
      body = {
        'protocolVersion': 2,
        'kind': 'empty',
        'deviceGeneration': _generation,
        'events': const <Object>[],
        'nextCursor': 7,
      };
    } else if (path.endsWith('/actions')) {
      body = {
        'protocolVersion': 2,
        'type': 'message_accepted',
        'gatewayId': 'gateway-one',
        'channelId': _channelId,
        'messageId': 'client-one',
        'bufferId': 'buffer-one',
        'eventId': 'event-one',
        'sequence': 8,
      };
    } else {
      body = {
        ..._profileJson(
          revision: options.method == 'PUT' ? 5 : 4,
          deviceId: profileDeviceId,
        ),
        if (options.method == 'PUT') 'changed': true,
      };
    }
    return ResponseBody.fromString(
      jsonEncode(body),
      200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

final class _CapabilitySocketConnector implements HermesRelaySocketConnector {
  late Uri uri;

  @override
  HermesRelayLiveSocket connect({
    required Uri uri,
    required Map<String, Object> headers,
    required Duration connectTimeout,
  }) {
    this.uri = uri;
    return const _CapabilitySocket();
  }
}

final class _CapabilitySocket implements HermesRelayLiveSocket {
  const _CapabilitySocket();

  @override
  Future<void> close() async {}

  @override
  Stream<Object?> get frames => const Stream.empty();

  @override
  Future<void> get ready async {}
}

final class _FreshAuth implements HermesRelayAuthSession {
  @override
  String? currentAccessToken() => 'fresh-token';

  @override
  Future<bool> ensureValidToken() async => true;

  @override
  void verifyIdentity() {}
}

final class _MissingBearerAuth implements HermesRelayAuthSession {
  @override
  String? currentAccessToken() => null;

  @override
  Future<bool> ensureValidToken() async => false;

  @override
  void verifyIdentity() {}
}

final class _PostResponseOwnershipAuth implements HermesRelayAuthSession {
  int verifyCount = 0;

  @override
  String? currentAccessToken() => 'fresh-token';

  @override
  Future<bool> ensureValidToken() async => true;

  @override
  void verifyIdentity() {
    verifyCount++;
    if (verifyCount == 3) {
      throw const SyncOwnershipException(
        SyncOwnershipFailure.partitionNotReady,
      );
    }
  }
}
