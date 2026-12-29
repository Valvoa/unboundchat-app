// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';
import 'package:unboundchat/services/hermes/hermes_relay_capabilities.dart';
import 'package:unboundchat/services/hermes/hermes_relay_client.dart';
import 'package:unboundchat/services/hermes/hermes_relay_media.dart';
import 'package:unboundchat/services/hermes/hermes_relay_live.dart';
import 'package:unboundchat/services/hermes/hermes_relay_protocol.dart';
import 'package:unboundchat/services/hermes/hermes_relay_wire.dart';

const _gateway = 'gw-contract';
const _device = '11111111-1111-4111-8111-111111111111';
const _generation = '22222222-2222-4222-8222-222222222222';
final _fixtures = <String, Map<String, Object?>>{};

Map<String, Object?> _sample(String name) =>
    Map<String, Object?>.from(_fixtures[name]!['sample']! as Map);

void main() {
  // These are the same files imported by the public Worker route tests.
  final files =
      Directory('relay/test/fixtures/app-contract')
          .listSync()
          .whereType<File>()
          .where((file) => file.path.endsWith('.json'))
          .where((file) => !file.uri.pathSegments.last.startsWith('v3-'))
          .toList()
        ..sort((a, b) => a.path.compareTo(b.path));
  for (final file in files) {
    final name = file.uri.pathSegments.last.replaceFirst('.json', '');
    _fixtures[name] = Map<String, Object?>.from(
      jsonDecode(file.readAsStringSync()) as Map,
    );
  }
  test('shared contract fixtures are present', () {
    expect(files, isNotEmpty);
  });
  for (final name in _fixtures.keys) {
    test('$name accepts exact keys and rejects an extra key', () async {
      final sample = _sample(name);
      final keys = (_fixtures[name]!['keys']! as List).cast<String>();
      expect(sample.keys, unorderedEquals(keys));
      await _parse(name, sample);
      await expectLater(
        _parse(name, {...sample, 'unexpectedAppContractField': true}),
        throwsA(isA<HermesRelayWireException>()),
      );
    });
  }
  for (final parser in [
    HermesRelayManagementGateway.fromJson,
    HermesRelayManagementChannel.fromJson,
  ]) {
    final name = parser == HermesRelayManagementGateway.fromJson
        ? 'gateway-status'
        : 'channel';
    test('management $name uses the same strict contract', () {
      expect(() => parser(_sample(name)), returnsNormally);
      expect(
        () => parser({..._sample(name), 'unexpectedAppContractField': true}),
        throwsA(isA<HermesRelayWireException>()),
      );
    });
  }
}

Future<void> _parse(String name, Map<String, Object?> json) async {
  switch (name) {
    case 'live-frame':
      HermesRelayLiveFrame.parse(
        json,
        gatewayId: _gateway,
        now: DateTime.utc(2026),
      );
    case 'topology-changed':
      HermesRelayLiveFrame.parse(
        {..._sample('live-frame'), 'event': json},
        gatewayId: _gateway,
        now: DateTime.utc(2026),
      );
    case 'transient-reset':
      final frame = HermesRelayLiveFrame.parse(
        {..._sample('live-frame'), 'event': json},
        gatewayId: _gateway,
        now: DateTime.utc(2026),
      );
      // Invalid advisory hints are rejected by dropping them, not reconnecting.
      if (frame is HermesRelayDroppedTransientFrame) {
        throw HermesRelayWireException(frame.failure);
      }
    case 'gateway-status':
      HermesRelayGateway.fromJson(json);
    case 'channel':
      HermesRelayChannel.fromJson(json);
    case 'qualified-channel':
      HermesRelayQualifiedChannel.fromJson(json, expectedGatewayId: _gateway);
    case 'qualified-topology':
      HermesRelayQualifiedTopology.fromJson(
        json,
        expectedGatewayId: _gateway,
        expectedDeviceGeneration: _generation,
        expectedCapabilityRevision: 1,
      );
    case 'enrollment-token':
      HermesRelayEnrollmentCode.fromJson(json);
    case 'device-v1':
      HermesRelayDevice.fromJson(json);
    case 'device-v2':
      HermesRelayVersionedDevice.fromJson(json);
    case 'submission-v1':
      HermesRelaySubmission.fromJson(json);
    case 'message-accepted':
      HermesRelayMessageAccepted.fromJson(json);
    case 'prompt-answer-accepted':
      HermesRelayPromptAnswerAccepted.fromJson(json);
    case 'stop-requested':
      HermesRelayStopRequested.fromJson(json);
    case 'capability-profile':
      HermesRelayCapabilityProfile.fromJson(json);
    case 'capability-profile-update':
      HermesRelayCapabilityProfileUpdate.fromJson(json);
    case 'protocol-v1' || 'protocol-v2':
      HermesRelayProtocolDescriptor.fromJson(json);
    case 'event-v1':
      HermesRelayEventDto.fromJson(json);
    case 'event-v2':
      _event(json);
    case 'events-v1':
      HermesRelayEventPage.fromJson(json);
    case 'events-v2' || 'events-v2-empty' || 'events-v2-gap':
      _page(json);
    case 'history-gap':
      _page({..._sample('events-v2-gap'), 'gap': json});
    case 'ack-v2':
      HermesRelayAcknowledgementV2.fromJson(
        json,
        expectedDeviceGeneration: _generation,
        expectedThroughCursor: 1,
      );
    case 'media-disposition':
      await _mediaAck({
        ..._sample('media-ack'),
        'mediaDispositions': [json],
      });
    case 'media-ack':
      await _mediaAck(json);
    case 'media-context':
      HermesRelayMediaContext.fromJson(json);
    case 'media-upload-intent':
      HermesRelayMediaUploadIntent.fromJson(json);
    case 'media-send-intent' || 'media-send-intent-reply':
      HermesRelayMediaSendIntent.fromJson(json);
    case 'media-action-status':
      HermesRelayMediaActionStatus.fromJson(json);
    case 'event-metadata-base' ||
        'event-metadata-rich' ||
        'event-metadata-rich-bare' ||
        'event-metadata-rich-reply' ||
        'event-metadata-rich-reactions' ||
        'event-metadata-prompt' ||
        'event-metadata-media' ||
        'event-metadata-media-bare':
      _event({..._sample('event-v2'), 'metadata': json});
    case 'reaction':
      _event({
        ..._sample('event-v2'),
        'metadata': {
          ..._sample('event-metadata-rich'),
          'reactions': [json],
        },
      });
    case 'prompt':
      _prompt(json);
    case 'prompt-option':
      _prompt({
        ..._sample('prompt'),
        'options': [
          json,
          {'id': 'deny', 'label': 'Deny', 'style': 'danger'},
        ],
      });
    case 'prompt-option-bare':
      _prompt({
        ..._sample('prompt'),
        'kind': 'clarify',
        'options': [
          json,
          {'id': 'other', 'label': '✏️ Other (type your answer)'},
        ],
      });
    case 'media-descriptor' || 'media-recipient':
      _event({
        ..._sample('event-v2'),
        'metadata': {
          ..._sample('event-metadata-media'),
          if (name == 'media-descriptor') 'media': json else 'recipient': json,
        },
      });
    case 'gateway-list' ||
        'gateway-list-partial' ||
        'channel-list' ||
        'ack-v1' ||
        'preview-credential':
      // Envelope parsers are private. Call the real client over a local adapter.
      final dio = Dio()..httpClientAdapter = _ContractAdapter(json);
      final client = HermesRelayClient(
        baseUri: Uri.parse('https://relay.test'),
        dio: dio,
        auth: _ContractAuth(),
        now: () => DateTime.fromMillisecondsSinceEpoch(1700000000000),
      );
      try {
        switch (name) {
          case 'gateway-list' || 'gateway-list-partial':
            await client.listActiveGateways();
            await client.listManagementGateways();
          case 'channel-list':
            await client.listChannels(_gateway);
            await client.listManagementChannels(_gateway);
          case 'ack-v1':
            await client.acknowledge(
              gatewayId: _gateway,
              deviceId: _device,
              throughCursor: 1,
            );
          case 'preview-credential':
            await client.mintPreviewCredential(_gateway, _device);
        }
      } finally {
        dio.close(force: true);
      }
    default:
      fail('No Dart parser is assigned to shared fixture $name');
  }
}

void _page(Map<String, Object?> json) => HermesRelayEventPageV2.fromJson(
  json,
  expectedGatewayId: _gateway,
  expectedDeviceGeneration: _generation,
  afterCursor: 0,
  limit: 50,
  effectiveCapabilities: HermesRelayProtocolCapability.values.toSet(),
);

void _event(Map<String, Object?> json) => HermesRelayEventDto.fromV2Json(
  json,
  effectiveCapabilities: HermesRelayProtocolCapability.values
      .map((capability) => capability.wireName)
      .toSet(),
);

void _prompt(Map<String, Object?> json) => _event({
  ..._sample('event-v2'),
  'metadata': {..._sample('event-metadata-prompt'), 'prompt': json},
});

Future<void> _mediaAck(Map<String, Object?> json) async {
  final dio = Dio()..httpClientAdapter = _ContractAdapter(json);
  final client = HermesRelayClient(
    baseUri: Uri.parse('https://relay.test'),
    dio: dio,
    auth: _ContractAuth(),
  );
  try {
    await client.media.acknowledge(
      HermesRelayMediaRequest(
        gatewayId: _gateway,
        deviceId: _device,
        deviceGeneration: _generation,
        capabilityRevision: 1,
        protocol: HermesRelayProtocolDescriptor.fromJson(
          _sample('protocol-v2'),
          acceptedCapabilities: HermesRelayProtocolCapability.values.toSet(),
        ),
      ),
      throughCursor: 1,
      dispositions: [
        HermesMediaAcknowledgement(
          id: 1,
          transferFence: 1,
          eventId: _device,
          sequence: 1,
          mediaId: _device,
          disposition: HermesMediaLocalDisposition.saved,
          identity: const HermesMediaRemoteIdentity(
            accountGeneration: _device,
            gatewayGeneration: _generation,
            deviceId: _device,
            deviceGeneration: _generation,
          ),
          asset: HermesStoredMedia(
            version: const HermesMediaAssetVersion(_device, 1),
            direction: HermesMessageDirection.inbound,
            kind: HermesMediaKind.document,
            mimeType: 'application/octet-stream',
            displayName: 'Synthetic file',
            state: HermesMediaAssetState.ready,
            size: 5,
            sha256: '0' * 64,
            ciphertextSize: 165,
            ciphertextSha256: '0' * 64,
          ),
        ),
      ],
    );
  } finally {
    dio.close(force: true);
  }
}

final class _ContractAuth implements HermesRelayAuthSession {
  @override
  String currentAccessToken() => 'synthetic-contract-bearer';
  @override
  Future<bool> ensureValidToken() async => true;
  @override
  void verifyIdentity() {}
}

final class _ContractAdapter implements HttpClientAdapter {
  _ContractAdapter(this.json);
  final Map<String, Object?> json;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async => ResponseBody.fromString(
    jsonEncode(json),
    200,
    headers: {
      Headers.contentTypeHeader: [Headers.jsonContentType],
    },
  );

  @override
  void close({bool force = false}) {}
}
