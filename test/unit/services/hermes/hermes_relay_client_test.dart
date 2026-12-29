// SPDX-License-Identifier: MIT
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:test/test.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/services/logging/log_fields.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/features/hermes/hermes_cli_command.dart';
import 'package:unboundchat/services/hermes/hermes_relay_client.dart';
import 'package:unboundchat/services/hermes/hermes_relay_protocol.dart';
import 'package:unboundchat/services/hermes/hermes_relay_wire.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import 'package:unboundchat/features/hermes/hermes_messenger.dart';

import '../../../helpers/controlled_deadline_clock.dart';
import '../../../helpers/deployment_fixtures.dart';
import '../../../helpers/hermes_submission_fixture.dart';
import '../../../helpers/hermes_send_fixture.dart';

const _deviceGeneration = '11111111-1111-4111-8111-111111111111';
const _qualifiedDeviceId = '22222222-2222-4222-8222-222222222222';
const _capabilityOffer = 'typed_text_actions,typed_text_events,history_gaps';
const _discoveryCapabilityOffer =
    'typed_text_actions,typed_text_events,history_gaps,conversation_threads,history_gap_counts,interactive_prompts,'
    'linked_threads,live_stop,long_text,reaction_snapshots,'
    'reply_references,rich_text_events,transient_status,ui_blocks_v1,ui_blocks_v2,ui_blocks_v3';

void main() {
  test('Simple send reads the current naming switch on each request', () async {
    final reviewed = await prepareHermesSubmission(
      'gateway-one',
      'channel-one',
    );
    final adapter = _RelayAdapter();
    final lines = <String>[];
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    var preference = Completer<bool>();
    final client = HermesRelayClient(
      baseUri: Uri.parse('https://relay.example.test'),
      dio: Dio()..httpClientAdapter = adapter,
      auth: _FreshAuth(),
      chatNamingEnabled: () => preference.future,
    );
    final protocol = await client.discoverProtocol();
    for (final value in [false, true]) {
      preference = Completer<bool>();
      final requestCount = adapter.requests.length;
      final submission = reviewed.owner.dispatch(
        () => client.submitAction(
          gatewayId: 'gateway-one',
          deviceId: 'device-one',
          deviceGeneration: _deviceGeneration,
          capabilityRevision: 0,
          protocol: protocol,
          action: const HermesRelaySendTextAction(
            channelId: 'channel-one',
            clientMessageId: 'message-one',
            text: 'private-naming-canary',
          ),
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(adapter.requests, hasLength(requestCount));
      preference.complete(value);
      await submission;
      expect(
        adapter.requests.last.headers['X-Unbound-Chat-Naming-Enabled'],
        '$value',
      );
      expect(
        lines,
        contains(
          allOf(
            contains('operation=chat_naming_preference'),
            contains('enabled=$value'),
          ),
        ),
      );
    }
    expect(lines.join(), isNot(contains('private-naming-canary')));
  });

  test(
    'device add carries a grant; grant failure still sends as Free',
    () async {
      for (final fails in [false, true]) {
        final adapter = _RelayAdapter();
        final client = HermesRelayClient(
          baseUri: Uri.parse('https://relay.example.test'),
          auth: _FreshAuth(),
          dio: Dio()..httpClientAdapter = adapter,
          serviceGrant: () {
            if (fails) throw StateError('private-grant-canary');
            return 'signed-test-grant';
          },
        );
        await client.registerDevice('gateway-one', 'device /one');
        expect(
          adapter.requests.single.headers['X-Unbound-Service-Grant'],
          fails ? isNull : 'signed-test-grant',
        );
      }
    },
  );
  for (final (fault, expectedCode) in const [
    ('dns', AppErrorCode.providerNetworkError),
    ('refused', AppErrorCode.providerServiceUnavailable),
    ('timeout', AppErrorCode.providerTimeout),
    ('unauthorized', AppErrorCode.providerAuthenticationFailed),
    ('malformed', AppErrorCode.providerApiError),
  ]) {
    test('transport $fault keeps a distinct safe code and stage', () async {
      final client = HermesRelayClient(
        baseUri: Uri.parse('https://relay.example.test'),
        auth: _FreshAuth(),
        dio: Dio()..httpClientAdapter = _FaultAdapter(fault),
      );
      Object? failed;
      try {
        await client.discoverProtocol();
      } catch (error) {
        failed = error;
      }
      expect(failed, isA<LoggableError>());
      final safe = failed! as LoggableError;
      expect(safe.errorCode, expectedCode);
      expect(safe.fields['requestStage']!.encoded, 'protocol');
      expect(safe.fields, contains('failureClass'));
      expect(safe.fields, contains('lifecycleState'));
      expect(
        safe.fields.values.map((value) => value.encoded).join(),
        isNot(contains('PRIVATE')),
      );
      expect(stableDiagnosticErrorCode(failed, 'sync'), safe.errorCode);
    });
  }

  // Legacy fixtures have no paired gateways in the protected mode store.
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  test('counted gaps work on both plain and rich HTTP paths', () async {
    final adapter = _RelayAdapter()
      ..protocolBody = {
        'protocolVersion': 2,
        'capabilities': [
          'typed_text_actions',
          'typed_text_events',
          'history_gaps',
          'history_gap_counts',
        ],
        'actions': ['send_text'],
        'eventTypes': ['message_created', 'message_edited'],
      }
      ..versionedEventPageBody = {
        'protocolVersion': 2,
        'kind': 'gap',
        'deviceGeneration': _deviceGeneration,
        'events': <Object?>[],
        'nextCursor': 9,
        'gap': {
          'fromExclusive': 0,
          'throughCursor': 9,
          'reason': 'history_unavailable',
          'missed': [
            {'channelId': 'channel-one', 'messageCount': 12},
          ],
        },
      };
    final dio = Dio()..httpClientAdapter = adapter;
    addTearDown(() => dio.close(force: true));
    final client = HermesRelayClient(
      baseUri: Uri.parse('https://relay.example.test'),
      dio: dio,
      auth: _FreshAuth(),
    );
    final protocol = await client.discoverProtocol();
    final plain = await client.pageEventsV2(
      gatewayId: 'gateway-one',
      deviceId: 'device-one',
      deviceGeneration: _deviceGeneration,
      afterCursor: 0,
      protocol: protocol,
    );
    final rich = await client.pageRichEventsV2(
      gatewayId: 'gateway-one',
      deviceId: 'device-one',
      deviceGeneration: _deviceGeneration,
      afterCursor: 0,
      capabilityRevision: 0,
      effectiveCapabilities: hermesRelayRequiredBaseCapabilities,
      protocol: protocol,
    );
    for (final page in [plain, rich]) {
      expect((page as HermesRelayGapPageV2).gap.missed, {'channel-one': 12});
    }
    for (final request in adapter.requests) {
      expect(
        request.uri.queryParameters['accept']!.split(','),
        contains('history_gap_counts'),
      );
    }
  });

  test('stock text sends without a policy request or binding header', () async {
    final metadata = HermesSendFixture();
    final prepared = await prepareHermesSubmission(
      'gateway:one',
      'channel /one',
      sendFixture: metadata,
    );
    final adapter = _RelayAdapter();
    final client = HermesRelayClient(
      baseUri: Uri.parse('https://relay.example.test/base/'),
      dio: Dio()..httpClientAdapter = adapter,
      auth: _FreshAuth(),
    );
    await prepared.owner.dispatch(
      () => client.submitText(
        gatewayId: 'gateway:one',
        channelId: 'channel /one',
        clientMessageId: 'stock-id',
        text: 'stock text',
      ),
    );
    expect(adapter.requests.map((r) => '${r.method} ${r.uri.path}'), [
      'POST /base/v1/relay/gateways/gateway:one/messages',
    ]);
    expect(
      adapter.requests.single.headers.keys.map((k) => k.toLowerCase()),
      isNot(contains('x-unbound-transfer-binding')),
    );
  });

  test(
    'APNs context is exact while FCM and legacy unknown pairs keep their contract',
    () async {
      final previousProfile = BackendBuildProfile.debugSelectedOverride;
      BackendBuildProfile.debugSelectedOverride = DeploymentFixtures.production;
      addTearDown(
        () => BackendBuildProfile.debugSelectedOverride = previousProfile,
      );
      final adapter = _RelayAdapter();
      final client = HermesRelayClient(
        baseUri: Uri.parse('https://relay.example.test'),
        dio: Dio()..httpClientAdapter = adapter,
        auth: _FreshAuth(),
        socketConnector: _SocketConnector(),
      );
      for (final token in [
        const HermesPushToken(HermesPushProvider.fcm, 'original-fcm'),
        const HermesPushToken(HermesPushProvider.apns, 'abababababababab'),
        const HermesPushToken(
          HermesPushProvider.apns,
          'abababababababab',
          environment: 'sandbox',
          topic: 'com.marko.unboundchat',
        ),
        const HermesPushToken(
          HermesPushProvider.apns,
          'abababababababab',
          environment: 'production',
          topic: 'com.marko.unboundchat',
        ),
      ]) {
        await client.putPushToken(
          gatewayId: 'gateway',
          deviceId: 'device',
          token: token,
        );
      }
      expect(adapter.requests.map((request) => request.data), [
        {'provider': 'fcm', 'token': 'original-fcm'},
        {'provider': 'apns', 'token': 'abababababababab'},
        {
          'provider': 'apns',
          'token': 'abababababababab',
          'environment': 'sandbox',
          'topic': 'com.marko.unboundchat',
        },
        {
          'provider': 'apns',
          'token': 'abababababababab',
          'environment': 'production',
          'topic': 'com.marko.unboundchat',
        },
      ]);
      for (final token in [
        const HermesPushToken(
          HermesPushProvider.apns,
          'abababababababab',
          environment: 'sandbox',
        ),
        const HermesPushToken(
          HermesPushProvider.apns,
          'abababababababab',
          environment: 'production',
          topic: 'foreign',
        ),
        const HermesPushToken(
          HermesPushProvider.apns,
          'abababababababab',
          environment: 'development',
          topic: 'com.marko.unboundchat',
        ),
        const HermesPushToken(HermesPushProvider.apns, 'odd'),
        const HermesPushToken(
          HermesPushProvider.fcm,
          'original-fcm',
          environment: 'sandbox',
        ),
      ]) {
        await expectLater(
          client.putPushToken(
            gatewayId: 'gateway',
            deviceId: 'device',
            token: token,
          ),
          throwsArgumentError,
        );
      }
      expect(adapter.requests, hasLength(4));
    },
  );

  test('bounds dedicated Dio connection setup to the request timeout', () {
    final dio = Dio();
    expect(dio.options.connectTimeout, isNull);

    HermesRelayClient(
      baseUri: Uri.parse('https://relay.example.test'),
      dio: dio,
      auth: _FreshAuth(),
      socketConnector: _SocketConnector(),
    );

    expect(dio.options.connectTimeout, const Duration(seconds: 15));
  });

  test('management uses exact routes bodies and timestamp units', () async {
    final adapter = _ManagementAdapter();
    final client = HermesRelayClient(
      baseUri: Uri.parse('https://relay.example.test/base/'),
      dio: Dio()..httpClientAdapter = adapter,
      auth: _FreshAuth(),
      socketConnector: _SocketConnector(),
    );

    final gateways = await client.listManagementGateways();
    final channels = await client.listManagementChannels('gateway /one');
    final enrollment = await client.issueEnrollmentCode();
    final created = await client.createChannel(
      gatewayId: 'gateway /one',
      displayName: '  General  ',
    );
    final renamed = await client.renameChannel(
      gatewayId: 'gateway /one',
      channelId: 'channel /one',
      displayName: '  News  ',
    );
    final archived = await client.setArchived(
      gatewayId: 'gateway /one',
      channelId: 'channel /one',
      archived: true,
    );
    await client.deleteChannel(
      gatewayId: 'gateway /one',
      channelId: 'channel /one',
    );
    await client.revokeGateway('gateway /one');

    expect(gateways.single.connected, isTrue);
    expect(gateways.single.createdAt, DateTime.utc(2026, 9, 1, 12, 34, 56));
    expect(channels.single.home, isTrue);
    expect(enrollment.code, 'opaque-enrollment-code');
    expect(enrollment.expiresAt, DateTime.utc(2026, 9, 1, 12, 39, 56));
    expect(created.displayName, 'General');
    expect(renamed.displayName, 'News');
    expect(archived.archived, isTrue);
    expect(adapter.requests.map((request) => request.method), [
      'GET',
      'GET',
      'POST',
      'POST',
      'PATCH',
      'PATCH',
      'DELETE',
      'DELETE',
    ]);
    expect(adapter.requests.map((request) => request.uri.toString()), [
      'https://relay.example.test/base/v1/relay/gateways',
      'https://relay.example.test/base/v1/relay/gateways/gateway%20%2Fone/channels',
      'https://relay.example.test/base/v1/relay/enrollment-tokens',
      'https://relay.example.test/base/v1/relay/gateways/gateway%20%2Fone/channels',
      'https://relay.example.test/base/v1/relay/gateways/gateway%20%2Fone/channels/channel%20%2Fone',
      'https://relay.example.test/base/v1/relay/gateways/gateway%20%2Fone/channels/channel%20%2Fone',
      'https://relay.example.test/base/v1/relay/gateways/gateway%20%2Fone/channels/channel%20%2Fone',
      'https://relay.example.test/base/v1/relay/gateways/gateway%20%2Fone',
    ]);
    expect(adapter.requests[2].data, isNull);
    expect(adapter.requests[3].data, {'displayName': 'General'});
    expect(adapter.requests[4].data, {'displayName': 'News'});
    expect(adapter.requests[5].data, {'archived': true});
    expect(adapter.requests[6].data, isNull);
    expect(adapter.requests[7].data, isNull);
  });

  test('management validates 120 UTF-16 units before transport', () async {
    final adapter = _ManagementAdapter();
    final client = HermesRelayClient(
      baseUri: Uri.parse('https://relay.example.test'),
      dio: Dio()..httpClientAdapter = adapter,
      auth: _FreshAuth(),
      socketConnector: _SocketConnector(),
    );
    final sixtyEmoji = List.filled(60, '😀').join();
    final sixtyOneEmoji = List.filled(61, '😀').join();

    expect(sixtyEmoji.length, 120);
    await client.createChannel(
      gatewayId: 'gateway /one',
      displayName: sixtyEmoji,
    );
    await expectLater(
      client.createChannel(
        gatewayId: 'gateway /one',
        displayName: sixtyOneEmoji,
      ),
      throwsA(isA<HermesRelayWireException>()),
    );

    expect(adapter.requests, hasLength(1));
  });

  test('management keeps status code error code and Retry-After', () async {
    final adapter = _ManagementAdapter(
      failureStatus: 429,
      failureCode: 'channel_quota_exceeded',
      retryAfter: '120',
    );
    final client = HermesRelayClient(
      baseUri: Uri.parse('https://relay.example.test'),
      dio: Dio()..httpClientAdapter = adapter,
      auth: _FreshAuth(),
      socketConnector: _SocketConnector(),
    );

    await expectLater(
      client.createChannel(gatewayId: 'gateway /one', displayName: 'General'),
      throwsA(
        isA<HermesRelayTransportException>()
            .having((error) => error.statusCode, 'statusCode', 429)
            .having(
              (error) => error.code,
              'code',
              HermesRelayErrorCode.channelQuotaExceeded,
            )
            .having(
              (error) => error.retryAfter,
              'retryAfter',
              const Duration(minutes: 2),
            ),
      ),
    );
  });

  test('both terminal account wire codes map to account deleting', () async {
    for (final wireCode in ['account_deleting', 'account_deleted']) {
      final client = HermesRelayClient(
        baseUri: Uri.parse('https://relay.example.test'),
        dio: Dio()
          ..httpClientAdapter = _ManagementAdapter(
            failureStatus: 409,
            failureCode: wireCode,
          ),
        auth: _FreshAuth(),
        socketConnector: _SocketConnector(),
      );

      await expectLater(
        client.issueEnrollmentCode(),
        throwsA(
          isA<HermesRelayTransportException>().having(
            (error) => error.code,
            'code for $wireCode',
            HermesRelayErrorCode.accountDeleting,
          ),
        ),
      );
    }
  });

  test(
    'management retains every validated response after ownership loss',
    () async {
      final cases =
          <
            ({
              String name,
              Future<Object?> Function(HermesRelayClient client) invoke,
              Matcher response,
            })
          >[
            (
              name: 'gateway list',
              invoke: (client) => client.listManagementGateways(),
              response: isA<List<HermesRelayManagementGateway>>(),
            ),
            (
              name: 'channel list',
              invoke: (client) => client.listManagementChannels('gateway /one'),
              response: isA<List<HermesRelayManagementChannel>>(),
            ),
            (
              name: 'enrollment',
              invoke: (client) => client.issueEnrollmentCode(),
              response: isA<HermesRelayEnrollmentCode>(),
            ),
            (
              name: 'create',
              invoke: (client) => client.createChannel(
                gatewayId: 'gateway /one',
                displayName: 'General',
              ),
              response: isA<HermesRelayManagementChannel>(),
            ),
            (
              name: 'rename',
              invoke: (client) => client.renameChannel(
                gatewayId: 'gateway /one',
                channelId: 'channel /one',
                displayName: 'News',
              ),
              response: isA<HermesRelayManagementChannel>(),
            ),
            (
              name: 'archive',
              invoke: (client) => client.setArchived(
                gatewayId: 'gateway /one',
                channelId: 'channel /one',
                archived: true,
              ),
              response: isA<HermesRelayManagementChannel>(),
            ),
            (
              name: 'delete channel',
              invoke: (client) async {
                await client.deleteChannel(
                  gatewayId: 'gateway /one',
                  channelId: 'channel /one',
                );
                return null;
              },
              response: isNull,
            ),
            (
              name: 'revoke gateway',
              invoke: (client) async {
                await client.revokeGateway('gateway /one');
                return null;
              },
              response: isNull,
            ),
          ];

      for (final testCase in cases) {
        final adapter = _ManagementAdapter();
        final auth = _PostResponseOwnershipAuth();
        final client = HermesRelayClient(
          baseUri: Uri.parse('https://relay.example.test'),
          dio: Dio()..httpClientAdapter = adapter,
          auth: auth,
          socketConnector: _SocketConnector(),
        );

        try {
          await testCase.invoke(client);
          fail('${testCase.name} should lose ownership after its response');
        } on HermesRelayManagementResponseWithoutIdentity catch (error) {
          expect(error.response, testCase.response, reason: testCase.name);
          expect(
            error.toString(),
            allOf(
              isNot(contains('opaque-enrollment-code')),
              isNot(contains('gateway /one')),
            ),
          );
        }
        expect(adapter.requests, hasLength(1), reason: testCase.name);
        expect(auth.verifyCount, 3, reason: testCase.name);
      }
    },
  );

  test(
    'management rejects a mismatched response before retaining it',
    () async {
      final adapter = _ManagementAdapter(channelGatewayId: 'wrong-gateway');
      final auth = _PostResponseOwnershipAuth();
      final client = HermesRelayClient(
        baseUri: Uri.parse('https://relay.example.test'),
        dio: Dio()..httpClientAdapter = adapter,
        auth: auth,
        socketConnector: _SocketConnector(),
      );

      await expectLater(
        client.createChannel(gatewayId: 'gateway /one', displayName: 'General'),
        throwsA(isA<HermesRelayWireException>()),
      );

      expect(adapter.requests, hasLength(1));
      expect(auth.verifyCount, 2);
    },
  );

  test('messenger HTTP still rejects post-response ownership loss', () async {
    final reviewed = await prepareHermesSubmission(
      'gateway:one',
      'channel /one',
    );
    final adapter = _RelayAdapter();
    final client = HermesRelayClient(
      baseUri: Uri.parse('https://relay.example.test'),
      dio: Dio()..httpClientAdapter = adapter,
      auth: _PostResponseOwnershipAuth(),
      socketConnector: _SocketConnector(),
    );

    await expectLater(
      reviewed.owner.dispatch(
        () => client.submitText(
          gatewayId: 'gateway:one',
          channelId: 'channel /one',
          clientMessageId: 'stable-id',
          text: 'private text',
        ),
      ),
      throwsA(isA<SyncOwnershipException>()),
    );
    expect(adapter.requests, hasLength(1));

    expectHermesContentWithoutBinding(adapter.requests);
  });

  test('management ownership loss before POST sends no request', () async {
    final adapter = _ManagementAdapter();
    final client = HermesRelayClient(
      baseUri: Uri.parse('https://relay.example.test'),
      dio: Dio()..httpClientAdapter = adapter,
      auth: _PreRequestOwnershipLossAuth(),
      socketConnector: _SocketConnector(),
    );

    await expectLater(
      client.createChannel(gatewayId: 'gateway /one', displayName: 'General'),
      throwsA(isA<SyncOwnershipException>()),
    );
    expect(adapter.requests, isEmpty);
  });

  test('uses exact paths bodies and a fresh bearer for every call', () async {
    final reviewed = await prepareHermesSubmission(
      'gateway:one',
      'channel /one',
    );
    final adapter = _RelayAdapter();
    final auth = _FreshAuth();
    final sockets = _SocketConnector();
    final client = HermesRelayClient(
      baseUri: Uri.parse('https://relay.example.test/base/'),
      dio: Dio()..httpClientAdapter = adapter,
      auth: auth,
      socketConnector: sockets,
    );
    const gatewayId = 'gateway /one';
    const contentGatewayId = 'gateway:one';
    const channelId = 'channel /one';
    const deviceId = 'device /one';

    expect((await client.listActiveGateways()).single.gatewayId, gatewayId);
    expect((await client.listChannels(gatewayId)).single.channelId, channelId);
    await client.registerDevice(gatewayId, deviceId);
    final submitted = await reviewed.owner.dispatch(
      () => client.submitText(
        gatewayId: contentGatewayId,
        channelId: channelId,
        clientMessageId: 'stable-id',
        text: 'private text',
      ),
    );
    expect(submitted.sequence, 4);
    final page = await client.pageEvents(
      gatewayId: gatewayId,
      deviceId: deviceId,
      afterCursor: 0,
      limit: 50,
    );
    expect(page.events.single.direction.name, 'appToHermes');
    await client.acknowledge(
      gatewayId: gatewayId,
      deviceId: deviceId,
      throughCursor: 4,
    );
    final socket = await client.openLive(
      gatewayId: gatewayId,
      deviceId: deviceId,
    );
    await socket.close();
    const token = 'push-token-private-canary';
    await client.putPushToken(
      gatewayId: gatewayId,
      deviceId: deviceId,
      token: const HermesPushToken(HermesPushProvider.fcm, token),
    );
    await client.deletePushToken(gatewayId: gatewayId, deviceId: deviceId);

    expect(auth.ensureCount, 9);
    expect(auth.readCount, 9);
    expect(
      adapter.requests.map((request) => request.headers['Authorization']),
      [
        'Bearer fresh-1',
        'Bearer fresh-2',
        'Bearer fresh-3',
        'Bearer fresh-4',
        'Bearer fresh-5',
        'Bearer fresh-6',
        'Bearer fresh-8',
        'Bearer fresh-9',
      ],
    );
    expect(sockets.headers.single['Authorization'], 'Bearer fresh-7');
    expect(adapter.requests.map((request) => request.uri.toString()), [
      'https://relay.example.test/base/v1/relay/gateways',
      'https://relay.example.test/base/v1/relay/gateways/gateway%20%2Fone/channels',
      'https://relay.example.test/base/v1/relay/gateways/gateway%20%2Fone/devices',
      'https://relay.example.test/base/v1/relay/gateways/gateway:one/messages',
      'https://relay.example.test/base/v1/relay/gateways/gateway%20%2Fone/events?deviceId=device+%2Fone&after=0&limit=50',
      'https://relay.example.test/base/v1/relay/gateways/gateway%20%2Fone/devices/device%20%2Fone/ack',
      'https://relay.example.test/base/v1/relay/gateways/gateway%20%2Fone/devices/device%20%2Fone/push-token',
      'https://relay.example.test/base/v1/relay/gateways/gateway%20%2Fone/devices/device%20%2Fone/push-token',
    ]);
    expect(
      sockets.uris.single.toString(),
      'wss://relay.example.test/base/v1/relay/gateways/gateway%20%2Fone/live?deviceId=device+%2Fone',
    );
    expect(adapter.requests[2].data, {'deviceId': deviceId});
    expect(adapter.requests[3].data, {
      'channelId': channelId,
      'clientMessageId': 'stable-id',
      'text': 'private text',
    });
    expect(adapter.requests[5].data, {'throughCursor': 4});
    expect(adapter.requests[6].data, {'provider': 'fcm', 'token': token});
    expect(
      [
        ...adapter.requests.map((request) => request.uri.toString()),
        ...sockets.uris.map((uri) => uri.toString()),
      ].join(' '),
      isNot(contains(token)),
    );

    expectHermesContentWithoutBinding(adapter.requests);
  });

  test(
    'reviewed original cannot dispatch to an invalid foreign route',
    () async {
      final metadata = HermesSendFixture();
      final reviewed = await prepareHermesSubmission(
        'gateway:one',
        'channel /one',
        sendFixture: metadata,
      );
      final adapter = _RelayAdapter();
      final client = HermesRelayClient(
        baseUri: Uri.parse('https://relay.example.test/base/'),
        dio: Dio()..httpClientAdapter = adapter,
        auth: _FreshAuth(),
        socketConnector: _SocketConnector(),
      );
      await expectLater(
        reviewed.owner.dispatch(
          () => client.submitText(
            gatewayId: 'gateway /one',
            channelId: 'channel /one',
            clientMessageId: 'stable-id',
            text: 'private text',
          ),
        ),
        throwsA(
          isA<HermesMessengerException>().having(
            (error) => error.reason,
            'foreign dispatch never inherits original authority',
            HermesMessengerFailure.gatewayEpochMismatch,
          ),
        ),
      );
      expect(adapter.requests, isEmpty);
    },
  );

  test('app requests and CLI keep the same configured path prefix', () async {
    const cases = [
      (
        base: 'https://relay.example.test',
        request: 'https://relay.example.test/v1/relay/gateways',
        connector: 'wss://relay.example.test/relay',
      ),
      (
        base: 'https://relay.example.test/',
        request: 'https://relay.example.test/v1/relay/gateways',
        connector: 'wss://relay.example.test/relay',
      ),
      (
        base: 'https://relay.example.test:9443/base//proxy/',
        request:
            'https://relay.example.test:9443/base//proxy/v1/relay/gateways',
        connector: 'wss://relay.example.test:9443/base//proxy/relay',
      ),
      (
        base: 'https://relay.example.test/relay',
        request: 'https://relay.example.test/relay/v1/relay/gateways',
        connector: 'wss://relay.example.test/relay/relay',
      ),
    ];

    for (final testCase in cases) {
      final adapter = _RelayAdapter();
      final baseUri = Uri.parse(testCase.base);
      final client = HermesRelayClient(
        baseUri: baseUri,
        dio: Dio()..httpClientAdapter = adapter,
        auth: _FreshAuth(),
        socketConnector: _SocketConnector(),
      );

      await client.listActiveGateways();
      final commands = buildHermesCliCommands(
        enrollmentCode: 'opaque-code',
        relayBaseUri: baseUri,
      );

      expect(adapter.requests.single.uri.toString(), testCase.request);
      expect(
        commands.enrollment,
        contains("--connector-url '${testCase.connector}'"),
      );
    }
  });

  test(
    'submit errors expose only whitelisted codes and bounded retry time',
    () async {
      final reviewed = await prepareHermesSubmission(
        'gateway:one',
        'channel /one',
      );
      final adapter = _RelayAdapter()
        ..messageStatus = 429
        ..messageError = 'inbound_queue_quota_exceeded'
        ..messageRetryAfter = '120';
      final client = HermesRelayClient(
        baseUri: Uri.parse('https://relay.example.test'),
        dio: Dio()..httpClientAdapter = adapter,
        auth: _FreshAuth(),
        socketConnector: _SocketConnector(),
        now: () => DateTime.utc(2026, 9, 6, 12),
      );

      await expectLater(
        reviewed.owner.dispatch(
          () => client.submitText(
            gatewayId: 'gateway:one',
            channelId: 'channel /one',
            clientMessageId: 'stable-id',
            text: 'private text',
          ),
        ),
        throwsA(
          isA<HermesRelayTransportException>()
              .having(
                (error) => error.code,
                'code',
                HermesRelayErrorCode.inboundQueueQuotaExceeded,
              )
              .having(
                (error) => error.retryAfter,
                'retryAfter',
                const Duration(minutes: 2),
              ),
        ),
      );

      adapter
        ..messageError = 'future_relay_error'
        ..messageRetryAfter = '7200';
      await expectLater(
        reviewed.owner.dispatch(
          () => client.submitText(
            gatewayId: 'gateway:one',
            channelId: 'channel /one',
            clientMessageId: 'stable-id',
            text: 'private text',
          ),
        ),
        throwsA(
          isA<HermesRelayTransportException>()
              .having((error) => error.code, 'code', isNull)
              .having((error) => error.retryAfter, 'retryAfter', isNull),
        ),
      );

      expectHermesContentWithoutBinding(adapter.requests);
    },
  );

  test(
    'receive recovery codes stay typed without raw response prose',
    () async {
      final reviewed = await prepareHermesSubmission(
        'gateway-one',
        'channel-one',
      );
      final adapter = _RelayAdapter()..messageStatus = 409;
      final client = HermesRelayClient(
        baseUri: Uri.parse('https://relay.example.test'),
        dio: Dio()..httpClientAdapter = adapter,
        auth: _FreshAuth(),
        socketConnector: _SocketConnector(),
      );
      const cases = {
        'cursor_ahead': HermesRelayErrorCode.cursorAhead,
        'device_generation_mismatch':
            HermesRelayErrorCode.deviceGenerationMismatch,
        'invalid_ack_cursor': HermesRelayErrorCode.invalidAckCursor,
        'ack_event_not_owned': HermesRelayErrorCode.ackEventNotOwned,
        'parent_archived': HermesRelayErrorCode.parentArchived,
        'channel_has_children': HermesRelayErrorCode.channelHasChildren,
      };

      for (final entry in cases.entries) {
        adapter.messageError = entry.key;
        try {
          await reviewed.owner.dispatch(
            () => client.submitText(
              gatewayId: 'gateway-one',
              channelId: 'channel-one',
              clientMessageId: 'stable-id',
              text: 'private text',
            ),
          );
          fail('expected ${entry.key} to be rejected');
        } on HermesRelayTransportException catch (error) {
          expect(error.code, entry.value);
          expect(error.toString(), isNot(contains(entry.key)));
        }
      }

      expectHermesContentWithoutBinding(adapter.requests);
    },
  );

  test(
    'submit Retry-After accepts an HTTP date inside the one-hour bound',
    () async {
      final reviewed = await prepareHermesSubmission(
        'gateway:one',
        'channel /one',
      );
      final adapter = _RelayAdapter()
        ..messageStatus = 503
        ..messageError = 'temporarily_unavailable'
        ..messageRetryAfter = 'Sun, 06 Sep 2026 12:30:00 GMT';
      final client = HermesRelayClient(
        baseUri: Uri.parse('https://relay.example.test'),
        dio: Dio()..httpClientAdapter = adapter,
        auth: _FreshAuth(),
        socketConnector: _SocketConnector(),
        now: () => DateTime.utc(2026, 9, 6, 12),
      );

      await expectLater(
        reviewed.owner.dispatch(
          () => client.submitText(
            gatewayId: 'gateway:one',
            channelId: 'channel /one',
            clientMessageId: 'stable-id',
            text: 'private text',
          ),
        ),
        throwsA(
          isA<HermesRelayTransportException>().having(
            (error) => error.retryAfter,
            'retryAfter',
            const Duration(minutes: 30),
          ),
        ),
      );

      expectHermesContentWithoutBinding(adapter.requests);
    },
  );

  test('fails closed before transport when auth has no fresh bearer', () async {
    final adapter = _RelayAdapter();
    final client = HermesRelayClient(
      baseUri: Uri.parse('https://relay.example.test'),
      dio: Dio()..httpClientAdapter = adapter,
      auth: _MissingAuth(),
      socketConnector: _SocketConnector(),
    );

    await expectLater(
      client.listActiveGateways(),
      throwsA(
        isA<HermesRelayTransportException>().having(
          (error) => error.failure,
          'failure',
          HermesRelayTransportFailure.unauthenticated,
        ),
      ),
    );
    expect(adapter.requests, isEmpty);
  });

  test(
    'closes a newly-created socket when connect readiness times out',
    () async {
      final socket = _ControlledSocket(
        readyError: TimeoutException('socket timeout'),
        closeError: StateError('close failed'),
      );
      final client = HermesRelayClient(
        baseUri: Uri.parse('https://relay.example.test'),
        dio: Dio()..httpClientAdapter = _RelayAdapter(),
        auth: _FreshAuth(),
        socketConnector: _ControlledConnector(socket),
      );

      await expectLater(
        client.openLive(gatewayId: 'gateway-one', deviceId: 'device-one'),
        throwsA(
          isA<HermesRelayTransportException>().having(
            (error) => error.failure,
            'failure',
            HermesRelayTransportFailure.timedOut,
          ),
        ),
      );
      expect(socket.closeCount, 1);
    },
  );

  test('socket cleanup cannot mask a readiness network error', () async {
    final socket = _ControlledSocket(
      readyError: StateError('socket unavailable'),
      closeError: StateError('close failed'),
    );
    final client = HermesRelayClient(
      baseUri: Uri.parse('https://relay.example.test'),
      dio: Dio()..httpClientAdapter = _RelayAdapter(),
      auth: _FreshAuth(),
      socketConnector: _ControlledConnector(socket),
    );

    await expectLater(
      client.openLive(gatewayId: 'gateway-one', deviceId: 'device-one'),
      throwsA(
        isA<HermesRelayTransportException>().having(
          (error) => error.failure,
          'failure',
          HermesRelayTransportFailure.networkUnavailable,
        ),
      ),
    );
    expect(socket.closeCount, 1);
  });

  test('wrapped socket handshake statuses remain remote rejections', () async {
    for (final status in [401, 403]) {
      final socket = _ControlledSocket(
        readyError: WebSocketChannelException.from(
          WebSocketException('synthetic handshake rejection', status),
        ),
        closeError: StateError('cleanup failed'),
      );
      final client = HermesRelayClient(
        baseUri: Uri.parse('https://relay.example.test'),
        dio: Dio()..httpClientAdapter = _RelayAdapter(),
        auth: _FreshAuth(),
        socketConnector: _ControlledConnector(socket),
      );

      await expectLater(
        client.openLive(gatewayId: 'gateway-one', deviceId: 'device-one'),
        throwsA(
          isA<HermesRelayTransportException>()
              .having(
                (error) => error.failure,
                'failure',
                HermesRelayTransportFailure.remoteRejected,
              )
              .having((error) => error.statusCode, 'statusCode', status),
        ),
      );
      expect(socket.closeCount, 1);
    }
  });

  test('wrapped socket timeout and no-status failures stay distinct', () async {
    final cases = <(Object, HermesRelayTransportFailure)>[
      (
        WebSocketChannelException.from(
          const SocketException(
            'HTTP connection timed out after 0:00:15.000000',
          ),
        ),
        HermesRelayTransportFailure.timedOut,
      ),
      (
        WebSocketChannelException.from(
          TimeoutException('synthetic socket timeout'),
        ),
        HermesRelayTransportFailure.timedOut,
      ),
      (
        WebSocketChannelException.from(
          const WebSocketException('synthetic network failure'),
        ),
        HermesRelayTransportFailure.networkUnavailable,
      ),
    ];

    for (final (readyError, expectedFailure) in cases) {
      final socket = _ControlledSocket(readyError: readyError);
      final client = HermesRelayClient(
        baseUri: Uri.parse('https://relay.example.test'),
        dio: Dio()..httpClientAdapter = _RelayAdapter(),
        auth: _FreshAuth(),
        socketConnector: _ControlledConnector(socket),
      );

      await expectLater(
        client.openLive(gatewayId: 'gateway-one', deviceId: 'device-one'),
        throwsA(
          isA<HermesRelayTransportException>()
              .having((error) => error.failure, 'failure', expectedFailure)
              .having((error) => error.statusCode, 'statusCode', isNull),
        ),
      );
      expect(socket.closeCount, 1);
    }
  });

  test('an already typed socket error is preserved', () async {
    const original = HermesRelayTransportException(
      HermesRelayTransportFailure.remoteRejected,
      statusCode: 403,
    );
    final socket = _ControlledSocket(readyError: original);
    final client = HermesRelayClient(
      baseUri: Uri.parse('https://relay.example.test'),
      dio: Dio()..httpClientAdapter = _RelayAdapter(),
      auth: _FreshAuth(),
      socketConnector: _ControlledConnector(socket),
    );

    await expectLater(
      client.openLive(gatewayId: 'gateway-one', deviceId: 'device-one'),
      throwsA(same(original)),
    );
    expect(socket.closeCount, 1);
  });

  test('default IO socket keeps failed loopback upgrade status', () async {
    for (final status in [401, 403]) {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final requests = server.listen((request) {
        request.response.statusCode = status;
        unawaited(request.response.close());
      });
      final dio = Dio();
      final client = HermesRelayClient(
        baseUri: Uri.parse('http://127.0.0.1:${server.port}'),
        dio: dio,
        auth: _FreshAuth(),
      );

      try {
        await expectLater(
          client.openLive(gatewayId: 'gateway-one', deviceId: 'device-one'),
          throwsA(
            isA<HermesRelayTransportException>()
                .having(
                  (error) => error.failure,
                  'failure',
                  HermesRelayTransportFailure.remoteRejected,
                )
                .having((error) => error.statusCode, 'statusCode', status),
          ),
        );
      } finally {
        dio.close(force: true);
        await requests.cancel();
        await server.close(force: true);
      }
    }
  });

  test(
    'closes a ready socket when the post-await identity fence fails',
    () async {
      final socket = _ControlledSocket(closeError: StateError('close failed'));
      final client = HermesRelayClient(
        baseUri: Uri.parse('https://relay.example.test'),
        dio: Dio()..httpClientAdapter = _RelayAdapter(),
        auth: _IdentityChangingAuth(),
        socketConnector: _ControlledConnector(socket),
      );

      await expectLater(
        client.openLive(gatewayId: 'gateway-one', deviceId: 'device-one'),
        throwsStateError,
      );
      expect(socket.closeCount, 1);
    },
  );

  test(
    'rejects event pages that do not advance from the requested cursor',
    () async {
      final malformedPages = <Map<String, Object?>>[
        {'events': const <Object?>[], 'nextCursor': 5},
        {
          'events': [_eventJson(sequence: 4)],
          'nextCursor': 4,
        },
        {
          'events': [_eventJson(sequence: 3)],
          'nextCursor': 5,
        },
      ];

      for (final page in malformedPages) {
        final adapter = _RelayAdapter()..eventPageBody = page;
        final client = HermesRelayClient(
          baseUri: Uri.parse('https://relay.example.test'),
          dio: Dio()..httpClientAdapter = adapter,
          auth: _FreshAuth(),
          socketConnector: _SocketConnector(),
        );

        await expectLater(
          client.pageEvents(
            gatewayId: 'gateway /one',
            deviceId: 'device /one',
            afterCursor: 4,
          ),
          throwsA(
            isA<HermesRelayWireException>().having(
              (error) => error.failure,
              'failure',
              HermesRelayWireFailure.invalidSequence,
            ),
          ),
        );
      }
    },
  );

  test('event pages stream fragmented UTF-8 before decoding', () async {
    final encoded = utf8.encode(
      jsonEncode({
        'events': [
          {..._eventJson(sequence: 1), 'content': 'fragmented 😀 text'},
        ],
        'nextCursor': 1,
      }),
    );
    final adapter = _StreamingEventAdapter(
      Stream.fromIterable([
        Uint8List.fromList(encoded.sublist(0, 17)),
        Uint8List.fromList(encoded.sublist(17, 41)),
        Uint8List.fromList(encoded.sublist(41)),
      ]),
    );
    final client = HermesRelayClient(
      baseUri: Uri.parse('https://relay.example.test'),
      dio: Dio()..httpClientAdapter = adapter,
      auth: _FreshAuth(),
      socketConnector: _SocketConnector(),
    );

    final page = await client.pageEvents(
      gatewayId: 'gateway /one',
      deviceId: 'device /one',
      afterCursor: 0,
    );

    expect(page.events.single.content, 'fragmented 😀 text');
    expect(adapter.request?.responseType, ResponseType.stream);
    expect(adapter.requestCancelCount, 0);
  });

  test(
    'event pages fence ownership after the full body is validated',
    () async {
      final auth = _PostResponseOwnershipAuth();
      final body = jsonEncode({
        'events': [_eventJson(sequence: 1)],
        'nextCursor': 1,
      });
      final client = HermesRelayClient(
        baseUri: Uri.parse('https://relay.example.test'),
        dio: Dio()
          ..httpClientAdapter = _StreamingEventAdapter(
            Stream.value(Uint8List.fromList(utf8.encode(body))),
          ),
        auth: auth,
        socketConnector: _SocketConnector(),
      );

      await expectLater(
        client.pageEvents(
          gatewayId: 'gateway /one',
          deviceId: 'device /one',
          afterCursor: 0,
        ),
        throwsA(isA<SyncOwnershipException>()),
      );
      expect(auth.verifyCount, 3);
    },
  );

  test(
    'event body overflow cancels the open upstream before rejection',
    () async {
      var cancelCount = 0;
      var lateBytesOffered = false;
      var cancelledBeforeRejection = false;
      late StreamController<Uint8List> controller;
      controller = StreamController<Uint8List>(
        onListen: () {
          scheduleMicrotask(() {
            controller.add(Uint8List(128 * 1024));
            controller.add(Uint8List.fromList(const [0]));
            scheduleMicrotask(() {
              lateBytesOffered = true;
              controller.add(Uint8List.fromList(utf8.encode('{}')));
            });
          });
        },
        onCancel: () {
          cancelCount++;
        },
      );
      addTearDown(controller.close);
      final auth = _FreshAuth();
      final adapter = _StreamingEventAdapter(controller.stream);
      final client = HermesRelayClient(
        baseUri: Uri.parse('https://relay.example.test'),
        dio: Dio()..httpClientAdapter = adapter,
        auth: auth,
        socketConnector: _SocketConnector(),
      );

      final request = client
          .pageEvents(
            gatewayId: 'gateway /one',
            deviceId: 'device /one',
            afterCursor: 0,
          )
          .whenComplete(() {
            cancelledBeforeRejection = cancelCount == 1;
          });
      await expectLater(request, throwsA(isA<HermesRelayWireException>()));
      await Future<void>.delayed(Duration.zero);

      expect(cancelCount, 1);
      expect(adapter.requestCancelCount, 1);
      expect(cancelledBeforeRejection, isTrue);
      expect(lateBytesOffered, isTrue);
      expect(auth.verifyCount, 2);
    },
  );

  test(
    'event total deadline cancels despite timely body chunks',
    () async {
      var cancelCount = 0;
      var chunksSent = 0;
      var cancelledBeforeRejection = false;
      var settled = false;
      final body = StreamController<Uint8List>(
        onCancel: () {
          cancelCount++;
        },
      );
      addTearDown(body.close);
      final adapter = _StreamingEventAdapter(body.stream);
      final client = HermesRelayClient(
        baseUri: Uri.parse('https://relay.example.test'),
        dio: Dio()..httpClientAdapter = adapter,
        auth: _FreshAuth(),
        socketConnector: _SocketConnector(),
      );
      final clock = ControlledDeadlineClock();
      final timers = <Timer>[];
      var now = Duration.zero;

      late Future<void> request;
      await clock.run(() async {
        request = _recordTimers(
          timers,
          () => client
              .pageEvents(
                gatewayId: 'gateway /one',
                deviceId: 'device /one',
                afterCursor: 0,
              )
              .whenComplete(() {
                cancelledBeforeRejection = cancelCount == 1;
                settled = true;
              }),
        );
      });
      final outcome = expectLater(
        request,
        throwsA(
          isA<HermesRelayTransportException>().having(
            (error) => error.failure,
            'failure',
            HermesRelayTransportFailure.timedOut,
          ),
        ),
      );
      await pumpEventQueue();

      for (var at = 50; at < 15000; at += 50) {
        now = await _advanceTo(clock, now, Duration(milliseconds: at));
        if (!body.hasListener) break;
        chunksSent++;
        body.add(Uint8List.fromList(const [32]));
        await pumpEventQueue();
      }
      now = await _advanceTo(clock, now, const Duration(milliseconds: 14999));
      expect(settled, isFalse);
      expect(adapter.requestCancelCount, 0);
      expect(cancelCount, 0);
      expect(chunksSent, greaterThanOrEqualTo(299));
      expect(timers.where((timer) => timer.isActive), isNotEmpty);

      now = await _advanceTo(clock, now, const Duration(seconds: 15));
      expect(settled, isTrue);
      await outcome;
      expect(chunksSent, greaterThan(100));
      expect(adapter.requestCancelCount, 1);
      expect(cancelCount, 1);
      expect(cancelledBeforeRejection, isTrue);

      expect(timers.where((timer) => timer.isActive), isEmpty);
      final chunksAtDeadline = chunksSent;
      await _advanceTo(clock, now, const Duration(seconds: 75));
      expect(adapter.requestCancelCount, 1);
      expect(cancelCount, 1);
      expect(chunksSent, chunksAtDeadline);
    },
    timeout: const Timeout(Duration(seconds: 20)),
  );

  test('event cancellation leaves another Dio request alive', () async {
    var upstreamCancelCount = 0;
    late StreamController<Uint8List> body;
    body = StreamController<Uint8List>(
      onListen: () {
        scheduleMicrotask(() {
          body.add(Uint8List(128 * 1024));
          body.add(Uint8List.fromList(const [0]));
        });
      },
      onCancel: () {
        upstreamCancelCount++;
      },
    );
    addTearDown(body.close);
    final adapter = _ParallelRequestAdapter(body.stream);
    final client = HermesRelayClient(
      baseUri: Uri.parse('https://relay.example.test'),
      dio: Dio()..httpClientAdapter = adapter,
      auth: _FreshAuth(),
      socketConnector: _SocketConnector(),
    );

    final rejectedPage = client.pageEvents(
      gatewayId: 'gateway /one',
      deviceId: 'device /one',
      afterCursor: 0,
    );
    final gateways = client.listActiveGateways();

    await expectLater(rejectedPage, throwsA(isA<HermesRelayWireException>()));
    expect((await gateways).single.gatewayId, 'gateway /one');
    expect(adapter.eventCancelCount, 1);
    expect(adapter.gatewayCancelCount, 0);
    expect(upstreamCancelCount, 1);
  });

  test(
    'event body stream errors preserve timeout and network outcomes',
    () async {
      final cases = <(Object, HermesRelayTransportFailure)>[
        (
          DioException(
            requestOptions: RequestOptions(),
            type: DioExceptionType.receiveTimeout,
          ),
          HermesRelayTransportFailure.timedOut,
        ),
        (
          StateError('late stream failure'),
          HermesRelayTransportFailure.networkUnavailable,
        ),
      ];

      for (final (streamError, expectedFailure) in cases) {
        final client = HermesRelayClient(
          baseUri: Uri.parse('https://relay.example.test'),
          dio: Dio()
            ..httpClientAdapter = _StreamingEventAdapter(
              Stream<Uint8List>.error(streamError),
            ),
          auth: _FreshAuth(),
          socketConnector: _SocketConnector(),
        );

        await expectLater(
          client.pageEvents(
            gatewayId: 'gateway /one',
            deviceId: 'device /one',
            afterCursor: 0,
          ),
          throwsA(
            isA<HermesRelayTransportException>().having(
              (error) => error.failure,
              'failure',
              expectedFailure,
            ),
          ),
        );
      }
    },
  );

  test('streamed event rejection keeps status code and Retry-After', () async {
    final adapter = _StreamingEventAdapter(
      Stream.value(
        Uint8List.fromList(utf8.encode(jsonEncode({'error': 'cursor_ahead'}))),
      ),
      statusCode: 429,
      retryAfter: '120',
    );
    final auth = _FreshAuth();
    final client = HermesRelayClient(
      baseUri: Uri.parse('https://relay.example.test'),
      dio: Dio()..httpClientAdapter = adapter,
      auth: auth,
      socketConnector: _SocketConnector(),
    );

    await expectLater(
      client.pageEvents(
        gatewayId: 'gateway /one',
        deviceId: 'device /one',
        afterCursor: 0,
      ),
      throwsA(
        isA<HermesRelayTransportException>()
            .having((error) => error.statusCode, 'statusCode', 429)
            .having(
              (error) => error.code,
              'code',
              HermesRelayErrorCode.cursorAhead,
            )
            .having(
              (error) => error.retryAfter,
              'retryAfter',
              const Duration(minutes: 2),
            ),
      ),
    );
    expect(auth.verifyCount, 2);
  });

  test('oversized 401 event body keeps status and cancels upstream', () async {
    var upstreamCancelCount = 0;
    late StreamController<Uint8List> body;
    body = StreamController<Uint8List>(
      onListen: () {
        scheduleMicrotask(() {
          body.add(Uint8List(128 * 1024));
          body.add(Uint8List.fromList(const [0]));
        });
      },
      onCancel: () {
        upstreamCancelCount++;
      },
    );
    addTearDown(body.close);
    final adapter = _StreamingEventAdapter(body.stream, statusCode: 401);
    final client = HermesRelayClient(
      baseUri: Uri.parse('https://relay.example.test'),
      dio: Dio()..httpClientAdapter = adapter,
      auth: _FreshAuth(),
      socketConnector: _SocketConnector(),
    );

    await expectLater(
      client.pageEvents(
        gatewayId: 'gateway /one',
        deviceId: 'device /one',
        afterCursor: 0,
      ),
      throwsA(
        isA<HermesRelayTransportException>()
            .having(
              (error) => error.failure,
              'failure',
              HermesRelayTransportFailure.remoteRejected,
            )
            .having((error) => error.statusCode, 'statusCode', 401)
            .having((error) => error.code, 'code', isNull),
      ),
    );

    expect(adapter.requestCancelCount, 1);
    expect(upstreamCancelCount, 1);
  });

  test(
    'timely 429 body deadline keeps Retry-After and cancels upstream',
    () async {
      var upstreamCancelCount = 0;
      var chunksSent = 0;
      var settled = false;
      final body = StreamController<Uint8List>(
        onCancel: () {
          upstreamCancelCount++;
        },
      );
      addTearDown(body.close);
      final adapter = _StreamingEventAdapter(
        body.stream,
        statusCode: 429,
        retryAfter: '120',
      );
      final client = HermesRelayClient(
        baseUri: Uri.parse('https://relay.example.test'),
        dio: Dio()..httpClientAdapter = adapter,
        auth: _FreshAuth(),
        socketConnector: _SocketConnector(),
      );
      final clock = ControlledDeadlineClock();
      final timers = <Timer>[];
      var now = Duration.zero;

      late Future<void> request;
      await clock.run(() async {
        request = _recordTimers(
          timers,
          () => client
              .pageEvents(
                gatewayId: 'gateway /one',
                deviceId: 'device /one',
                afterCursor: 0,
              )
              .whenComplete(() => settled = true),
        );
      });
      final outcome = expectLater(
        request,
        throwsA(
          isA<HermesRelayTransportException>()
              .having(
                (error) => error.failure,
                'failure',
                HermesRelayTransportFailure.remoteRejected,
              )
              .having((error) => error.statusCode, 'statusCode', 429)
              .having(
                (error) => error.retryAfter,
                'retryAfter',
                const Duration(minutes: 2),
              ),
        ),
      );
      await pumpEventQueue();

      for (var at = 50; at < 15000; at += 50) {
        now = await _advanceTo(clock, now, Duration(milliseconds: at));
        if (!body.hasListener) break;
        chunksSent++;
        body.add(Uint8List.fromList(const [32]));
        await pumpEventQueue();
      }
      now = await _advanceTo(clock, now, const Duration(milliseconds: 14999));
      expect(settled, isFalse);
      expect(adapter.requestCancelCount, 0);
      expect(upstreamCancelCount, 0);
      expect(chunksSent, greaterThanOrEqualTo(299));
      expect(timers.where((timer) => timer.isActive), isNotEmpty);

      now = await _advanceTo(clock, now, const Duration(seconds: 15));
      expect(settled, isTrue);
      await outcome;
      expect(adapter.requestCancelCount, 1);
      expect(upstreamCancelCount, 1);

      expect(timers.where((timer) => timer.isActive), isEmpty);
      final chunksAtDeadline = chunksSent;
      await _advanceTo(clock, now, const Duration(seconds: 75));
      expect(adapter.requestCancelCount, 1);
      expect(upstreamCancelCount, 1);
      expect(chunksSent, chunksAtDeadline);
    },
    timeout: const Timeout(Duration(seconds: 20)),
  );

  test(
    'stalled 401 body keeps status and cancels upstream',
    () async {
      var upstreamCancelCount = 0;
      var settled = false;
      final body = StreamController<Uint8List>(
        onCancel: () {
          upstreamCancelCount++;
        },
      );
      addTearDown(body.close);
      final adapter = _StreamingEventAdapter(body.stream, statusCode: 401);
      final client = HermesRelayClient(
        baseUri: Uri.parse('https://relay.example.test'),
        dio: Dio()..httpClientAdapter = adapter,
        auth: _FreshAuth(),
        socketConnector: _SocketConnector(),
      );
      final clock = ControlledDeadlineClock();
      final timers = <Timer>[];
      var now = Duration.zero;

      late Future<void> request;
      await clock.run(() async {
        request = _recordTimers(
          timers,
          () => client
              .pageEvents(
                gatewayId: 'gateway /one',
                deviceId: 'device /one',
                afterCursor: 0,
              )
              .whenComplete(() => settled = true),
        );
      });
      final outcome = expectLater(
        request,
        throwsA(
          isA<HermesRelayTransportException>()
              .having(
                (error) => error.failure,
                'failure',
                HermesRelayTransportFailure.remoteRejected,
              )
              .having((error) => error.statusCode, 'statusCode', 401),
        ),
      );
      await pumpEventQueue();

      now = await _advanceTo(clock, now, const Duration(milliseconds: 14999));
      expect(settled, isFalse);
      expect(adapter.requestCancelCount, 0);
      expect(upstreamCancelCount, 0);
      expect(timers.where((timer) => timer.isActive), isNotEmpty);

      now = await _advanceTo(clock, now, const Duration(seconds: 15));
      expect(settled, isTrue);
      await outcome;
      expect(adapter.requestCancelCount, 1);
      expect(upstreamCancelCount, 1);

      expect(timers.where((timer) => timer.isActive), isEmpty);
      await _advanceTo(clock, now, const Duration(seconds: 75));
      expect(adapter.requestCancelCount, 1);
      expect(upstreamCancelCount, 1);
    },
    timeout: const Timeout(Duration(seconds: 20)),
  );

  test('429 body stream error keeps status and cancels upstream', () async {
    var upstreamCancelCount = 0;
    late StreamController<Uint8List> body;
    body = StreamController<Uint8List>(
      onListen: () {
        scheduleMicrotask(() {
          body.addError(StateError('synthetic body failure'));
        });
      },
      onCancel: () {
        upstreamCancelCount++;
      },
    );
    addTearDown(body.close);
    final adapter = _StreamingEventAdapter(
      body.stream,
      statusCode: 429,
      retryAfter: '120',
    );
    final client = HermesRelayClient(
      baseUri: Uri.parse('https://relay.example.test'),
      dio: Dio()..httpClientAdapter = adapter,
      auth: _FreshAuth(),
      socketConnector: _SocketConnector(),
    );

    await expectLater(
      client.pageEvents(
        gatewayId: 'gateway /one',
        deviceId: 'device /one',
        afterCursor: 0,
      ),
      throwsA(
        isA<HermesRelayTransportException>()
            .having(
              (error) => error.failure,
              'failure',
              HermesRelayTransportFailure.remoteRejected,
            )
            .having((error) => error.statusCode, 'statusCode', 429)
            .having(
              (error) => error.retryAfter,
              'retryAfter',
              const Duration(minutes: 2),
            ),
      ),
    );

    expect(adapter.requestCancelCount, 1);
    expect(upstreamCancelCount, 1);
  });

  test(
    'event response timeout covers the body after headers and cancels it',
    () async {
      var cancelCount = 0;
      var settled = false;
      final body = StreamController<Uint8List>(
        onCancel: () {
          cancelCount++;
        },
      );
      final client = HermesRelayClient(
        baseUri: Uri.parse('https://relay.example.test'),
        dio: Dio()..httpClientAdapter = _StreamingEventAdapter(body.stream),
        auth: _FreshAuth(),
        socketConnector: _SocketConnector(),
      );
      final clock = ControlledDeadlineClock();
      final timers = <Timer>[];
      var now = Duration.zero;

      late Future<void> request;
      await clock.run(() async {
        request = _recordTimers(
          timers,
          () => client
              .pageEvents(
                gatewayId: 'gateway /one',
                deviceId: 'device /one',
                afterCursor: 0,
              )
              .whenComplete(() => settled = true),
        );
      });
      final outcome = expectLater(
        request,
        throwsA(
          isA<HermesRelayTransportException>().having(
            (error) => error.failure,
            'failure',
            HermesRelayTransportFailure.timedOut,
          ),
        ),
      );
      await pumpEventQueue();

      now = await _advanceTo(clock, now, const Duration(milliseconds: 14999));
      expect(settled, isFalse);
      expect(cancelCount, 0);
      expect(timers.where((timer) => timer.isActive), isNotEmpty);

      now = await _advanceTo(clock, now, const Duration(seconds: 15));
      expect(settled, isTrue);
      await outcome;
      expect(cancelCount, 1);

      expect(timers.where((timer) => timer.isActive), isEmpty);
      await _advanceTo(clock, now, const Duration(seconds: 75));
      expect(cancelCount, 1);
      await body.close();
    },
    timeout: const Timeout(Duration(seconds: 20)),
  );

  test('uses exact opt-in v2 paths bodies and strict result types', () async {
    final reviewed = await prepareHermesSubmission(
      'gateway-one',
      'channel-one',
    );
    final adapter = _RelayAdapter();
    final client = HermesRelayClient(
      baseUri: Uri.parse('https://relay.example.test/base/'),
      dio: Dio()..httpClientAdapter = adapter,
      auth: _FreshAuth(),
      socketConnector: _SocketConnector(),
    );
    const gatewayId = 'gateway-one';
    const deviceId = 'device-one';
    const action = HermesRelaySendTextAction(
      channelId: 'channel-one',
      clientMessageId: 'message-one',
      text: 'private v2 text',
    );

    final protocol = await client.discoverProtocol();
    expect(protocol.protocolVersion, 2);
    expect(protocol.capabilities, hermesRelayRequiredBaseCapabilities);
    final device = await client.registerDeviceV2(
      gatewayId,
      deviceId,
      protocol: protocol,
    );
    expect(device.deviceGeneration, _deviceGeneration);
    final accepted = await reviewed.owner.dispatch(
      () => client.submitAction(
        gatewayId: gatewayId,
        deviceId: 'device-one',
        deviceGeneration: _deviceGeneration,
        capabilityRevision: 0,
        protocol: protocol,
        action: action,
      ),
    );
    expect(accepted.messageId, action.clientMessageId);
    final page = await client.pageEventsV2(
      gatewayId: gatewayId,
      deviceId: deviceId,
      deviceGeneration: device.deviceGeneration,
      afterCursor: 0,
      limit: 50,
      protocol: protocol,
    );
    expect(page, isA<HermesRelayEventsPageV2>());
    final ack = await client.acknowledgeV2(
      gatewayId: gatewayId,
      deviceId: deviceId,
      deviceGeneration: device.deviceGeneration,
      throughCursor: 1,
      protocol: protocol,
    );
    expect(ack.throughCursor, 1);

    expect(adapter.requests.map((request) => request.uri.toString()), [
      'https://relay.example.test/base/v1/relay/protocol?maxVersion=3&accept=typed_text_actions%2Ctyped_text_events%2Chistory_gaps%2Cconversation_threads%2Chistory_gap_counts%2Cinteractive_prompts%2Clinked_threads%2Clive_stop%2Clong_text%2Creaction_snapshots%2Creply_references%2Crich_text_events%2Ctransient_status%2Cui_blocks_v1%2Cui_blocks_v2%2Cui_blocks_v3',
      'https://relay.example.test/base/v1/relay/gateways/gateway-one/devices?protocolVersion=2&accept=typed_text_actions%2Ctyped_text_events%2Chistory_gaps',
      'https://relay.example.test/base/v1/relay/gateways/gateway-one/actions?protocolVersion=2&accept=typed_text_actions%2Ctyped_text_events%2Chistory_gaps&deviceId=device-one&deviceGeneration=11111111-1111-4111-8111-111111111111&capabilityRevision=0',
      'https://relay.example.test/base/v1/relay/gateways/gateway-one/events?protocolVersion=2&accept=typed_text_actions%2Ctyped_text_events%2Chistory_gaps&deviceId=device-one&deviceGeneration=11111111-1111-4111-8111-111111111111&after=0&limit=50',
      'https://relay.example.test/base/v1/relay/gateways/gateway-one/devices/device-one/ack?protocolVersion=2&accept=typed_text_actions%2Ctyped_text_events%2Chistory_gaps&deviceGeneration=11111111-1111-4111-8111-111111111111',
    ]);
    expect(
      adapter.requests.first.uri.queryParameters['accept'],
      _discoveryCapabilityOffer,
    );
    for (final request in adapter.requests.skip(1)) {
      expect(request.uri.queryParameters['accept'], _capabilityOffer);
    }
    expect(adapter.requests[1].data, {'deviceId': deviceId});
    expect(adapter.requests[2].data, {
      'type': 'send_text',
      'channelId': action.channelId,
      'clientMessageId': action.clientMessageId,
      'text': action.text,
    });
    expect(adapter.requests[4].data, {'throughCursor': 1});

    expectHermesContentWithoutBinding(adapter.requests);
  });

  test(
    'qualified channels use exact authority query and seven-field rows',
    () async {
      final adapter = _RelayAdapter();
      final client = HermesRelayClient(
        baseUri: Uri.parse('https://relay.example.test/base/'),
        dio: Dio()..httpClientAdapter = adapter,
        auth: _FreshAuth(),
        socketConnector: _SocketConnector(),
      );

      final topology = await client.listQualifiedChannels(
        gatewayId: 'gateway-one',
        deviceId: _qualifiedDeviceId,
        deviceGeneration: _deviceGeneration,
        capabilityRevision: 7,
        protocol: _linkedProtocol(),
      );

      expect(topology.deviceGeneration, _deviceGeneration);
      expect(topology.capabilityRevision, 7);
      expect(topology.channels.single.parentChannelId, 'root-one');
      expect(topology.channels.single.createdAt, 1788244496000);
      expect(
        adapter.requests.single.uri.toString(),
        'https://relay.example.test/base/v1/relay/gateways/gateway-one/channels?'
        'protocolVersion=2&accept=typed_text_actions%2Ctyped_text_events%2C'
        'history_gaps%2Clinked_threads&deviceId=$_qualifiedDeviceId&'
        'deviceGeneration=$_deviceGeneration&capabilityRevision=7',
      );
    },
  );

  test(
    'qualified channel envelope and rows reject every authority mismatch',
    () {
      Map<String, Object?> valid() => {
        'protocolVersion': 2,
        'deviceGeneration': _deviceGeneration,
        'capabilityRevision': 7,
        'channels': [
          {
            'gatewayId': 'gateway-one',
            'channelId': 'child-one',
            'displayName': 'Child',
            'archived': false,
            'home': false,
            'createdAt': 1788244496000,
            'parentChannelId': 'root-one',
          },
        ],
      };

      final malformed = <Map<String, Object?>>[
        {
          ...valid(),
          'deviceGeneration': '22222222-2222-4222-8222-222222222222',
        },
        {...valid(), 'capabilityRevision': 8},
        {...valid(), 'unknown': true},
        {
          ...valid(),
          'channels': [
            {...(valid()['channels']! as List).single as Map<String, Object?>}
              ..remove('createdAt'),
          ],
        },
        {
          ...valid(),
          'channels': [
            {
              ...(valid()['channels']! as List).single as Map<String, Object?>,
              'gatewayId': 'gateway-two',
            },
          ],
        },
      ];
      for (final json in malformed) {
        expect(
          () => HermesRelayQualifiedTopology.fromJson(
            json,
            expectedGatewayId: 'gateway-one',
            expectedDeviceGeneration: _deviceGeneration,
            expectedCapabilityRevision: 7,
          ),
          throwsA(isA<HermesRelayWireException>()),
        );
      }
    },
  );

  test('a legacy descriptor blocks every v2 call before transport', () async {
    final adapter = _RelayAdapter();
    final client = HermesRelayClient(
      baseUri: Uri.parse('https://relay.example.test'),
      dio: Dio()..httpClientAdapter = adapter,
      auth: _FreshAuth(),
      socketConnector: _SocketConnector(),
    );
    final legacy = HermesRelayProtocolDescriptor.legacyV1();
    const action = HermesRelaySendTextAction(
      channelId: 'channel-one',
      clientMessageId: 'message-one',
      text: 'must not send',
    );
    final calls = <Future<Object?> Function()>[
      () => client.registerDeviceV2(
        'gateway-one',
        'device-one',
        protocol: legacy,
      ),
      () => client.submitAction(
        gatewayId: 'gateway-one',
        deviceId: 'device-one',
        deviceGeneration: _deviceGeneration,
        capabilityRevision: 0,
        protocol: legacy,
        action: action,
      ),
      () => client.pageEventsV2(
        gatewayId: 'gateway-one',
        deviceId: 'device-one',
        deviceGeneration: _deviceGeneration,
        afterCursor: 0,
        protocol: legacy,
      ),
      () => client.acknowledgeV2(
        gatewayId: 'gateway-one',
        deviceId: 'device-one',
        deviceGeneration: _deviceGeneration,
        throughCursor: 1,
        protocol: legacy,
      ),
    ];

    for (final call in calls) {
      await expectLater(call(), throwsA(isA<HermesRelayWireException>()));
    }
    expect(adapter.requests, isEmpty);
  });

  test('falls back to fixed v1 only when discovery returns 404', () async {
    final missingAdapter = _RelayAdapter()..protocolStatus = 404;
    final missingClient = HermesRelayClient(
      baseUri: Uri.parse('https://relay.example.test'),
      dio: Dio()..httpClientAdapter = missingAdapter,
      auth: _FreshAuth(),
      socketConnector: _SocketConnector(),
    );
    final fallback = await missingClient.discoverProtocol();
    expect(fallback.protocolVersion, 1);
    expect(fallback.capabilities, isEmpty);
    expect(missingAdapter.requests, hasLength(1));

    final changedClient = HermesRelayClient(
      baseUri: Uri.parse('https://relay.example.test'),
      dio: Dio()..httpClientAdapter = (_RelayAdapter()..protocolStatus = 404),
      auth: _IdentityChangingAuth(),
      socketConnector: _SocketConnector(),
    );
    await expectLater(changedClient.discoverProtocol(), throwsStateError);

    for (final status in [401, 500]) {
      final adapter = _RelayAdapter()..protocolStatus = status;
      final client = HermesRelayClient(
        baseUri: Uri.parse('https://relay.example.test'),
        dio: Dio()..httpClientAdapter = adapter,
        auth: _FreshAuth(),
        socketConnector: _SocketConnector(),
      );
      await expectLater(
        client.discoverProtocol(),
        throwsA(
          isA<HermesRelayTransportException>()
              .having(
                (error) => error.failure,
                'failure',
                HermesRelayTransportFailure.remoteRejected,
              )
              .having((error) => error.statusCode, 'statusCode', status),
        ),
      );
    }

    final timeoutAdapter = _RelayAdapter()
      ..protocolFailure = DioExceptionType.connectionTimeout;
    final timeoutClient = HermesRelayClient(
      baseUri: Uri.parse('https://relay.example.test'),
      dio: Dio()..httpClientAdapter = timeoutAdapter,
      auth: _FreshAuth(),
      socketConnector: _SocketConnector(),
    );
    await expectLater(
      timeoutClient.discoverProtocol(),
      throwsA(
        isA<HermesRelayTransportException>().having(
          (error) => error.failure,
          'failure',
          HermesRelayTransportFailure.timedOut,
        ),
      ),
    );

    final malformedAdapter = _RelayAdapter()
      ..protocolBody = {
        'protocolVersion': 2,
        'capabilities': ['typed_text_actions', 'typed_text_events'],
        'actions': ['send_text'],
        'eventTypes': ['message_created', 'message_edited'],
      };
    final malformedClient = HermesRelayClient(
      baseUri: Uri.parse('https://relay.example.test'),
      dio: Dio()..httpClientAdapter = malformedAdapter,
      auth: _FreshAuth(),
      socketConnector: _SocketConnector(),
    );
    await expectLater(
      malformedClient.discoverProtocol(),
      throwsA(isA<HermesRelayWireException>()),
    );
    expect(malformedAdapter.requests, hasLength(1));
  });

  test('never accepts a legacy page on the v2 event path', () async {
    final adapter = _RelayAdapter()
      ..versionedEventPageBody = {
        'events': [_eventJson(sequence: 1)],
        'nextCursor': 1,
      };
    final client = HermesRelayClient(
      baseUri: Uri.parse('https://relay.example.test'),
      dio: Dio()..httpClientAdapter = adapter,
      auth: _FreshAuth(),
      socketConnector: _SocketConnector(),
    );

    await expectLater(
      client.pageEventsV2(
        gatewayId: 'gateway-one',
        deviceId: 'device-one',
        deviceGeneration: _deviceGeneration,
        afterCursor: 0,
        protocol: _v2Protocol(),
      ),
      throwsA(isA<HermesRelayWireException>()),
    );
  });

  test('allows plaintext relay transport only on explicit loopback hosts', () {
    for (final value in [
      'https://relay.example.test',
      'http://localhost:8787',
      'http://127.0.0.1:8787',
      'http://[::1]:8787',
    ]) {
      expect(parseHermesRelayBaseUri(value), Uri.parse(value));
    }
    for (final value in [
      'http://relay.example.test',
      'http://192.0.2.20:8787',
      'ws://localhost:8787',
    ]) {
      expect(parseHermesRelayBaseUri(value), isNull);
      expect(
        () => HermesRelayClient(
          baseUri: Uri.parse(value),
          dio: Dio(),
          auth: _FreshAuth(),
          socketConnector: _SocketConnector(),
        ),
        throwsArgumentError,
      );
    }
  });
}

HermesRelayProtocolDescriptor _v2Protocol() =>
    HermesRelayProtocolDescriptor.fromJson({
      'protocolVersion': 2,
      'capabilities': [
        'typed_text_actions',
        'typed_text_events',
        'history_gaps',
      ],
      'actions': ['send_text'],
      'eventTypes': ['message_created', 'message_edited'],
    });

HermesRelayProtocolDescriptor _linkedProtocol() =>
    HermesRelayProtocolDescriptor.fromJson({
      'protocolVersion': 2,
      'capabilities': [
        'typed_text_actions',
        'typed_text_events',
        'history_gaps',
        'linked_threads',
      ],
      'actions': ['send_text'],
      'eventTypes': ['message_created', 'message_edited'],
    });

Map<String, Object?> _eventJson({required int sequence}) => {
  'eventId': 'event-$sequence',
  'sequence': sequence,
  'createdAt': 1788244496000,
  'type': 'message_created',
  'gatewayId': 'gateway /one',
  'channelId': 'channel /one',
  'messageId': 'message-$sequence',
  'direction': 'hermes_to_app',
  'content': 'content',
};

Map<String, Object?> _v2EventJson({required int sequence}) => {
  'eventId': 'event-$sequence',
  'sequence': sequence,
  'createdAt': 1788244496000,
  'type': 'message_created',
  'gatewayId': 'gateway-one',
  'channelId': 'channel-one',
  'messageId': 'message-$sequence',
  'direction': 'hermes_to_app',
  'content': 'content',
  'metadata': {'version': 1, 'contentKind': 'text', 'textFormat': 'plain'},
};

final class _FreshAuth implements HermesRelayAuthSession {
  int ensureCount = 0;
  int readCount = 0;
  int verifyCount = 0;

  @override
  Future<bool> ensureValidToken() async {
    ensureCount++;
    return true;
  }

  @override
  String? currentAccessToken() {
    readCount++;
    return 'fresh-$readCount';
  }

  @override
  void verifyIdentity() {
    verifyCount++;
  }
}

final class _MissingAuth implements HermesRelayAuthSession {
  @override
  String? currentAccessToken() => null;

  @override
  Future<bool> ensureValidToken() async => false;

  @override
  void verifyIdentity() {}
}

final class _IdentityChangingAuth implements HermesRelayAuthSession {
  int verifyCount = 0;

  @override
  String? currentAccessToken() => 'fresh-token';

  @override
  Future<bool> ensureValidToken() async => true;

  @override
  void verifyIdentity() {
    verifyCount++;
    if (verifyCount == 3) throw StateError('identity changed');
  }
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

final class _PreRequestOwnershipLossAuth implements HermesRelayAuthSession {
  @override
  String? currentAccessToken() => 'unreachable-token';

  @override
  Future<bool> ensureValidToken() async => true;

  @override
  void verifyIdentity() {
    throw const SyncOwnershipException(SyncOwnershipFailure.identityMismatch);
  }
}

final class _RelayAdapter implements HttpClientAdapter {
  final requests = <RequestOptions>[];
  Object? eventPageBody;
  Object? versionedEventPageBody;
  Object? protocolBody;
  Object? qualifiedChannelsBody;
  int protocolStatus = 200;
  int messageStatus = 201;
  String messageError = 'remote_error';
  String? messageRetryAfter;
  DioExceptionType? protocolFailure;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options);
    final path = options.uri.path;
    final Object body;
    var status = 200;
    if (path.endsWith('/protocol')) {
      final failure = protocolFailure;
      if (failure != null) {
        throw DioException(requestOptions: options, type: failure);
      }
      status = protocolStatus;
      body = status == 200
          ? protocolBody ??
                {
                  'protocolVersion': 2,
                  'capabilities': [
                    'typed_text_actions',
                    'typed_text_events',
                    'history_gaps',
                    'future_media',
                  ],
                  'actions': ['send_text'],
                  'eventTypes': ['message_created', 'message_edited'],
                }
          : {'error': status == 404 ? 'not_found' : 'remote_error'};
    } else if (path.endsWith('/gateways')) {
      body = {
        'gateways': [
          {
            'gatewayId': 'gateway /one',
            'state': 'active',
            'connected': true,
            'createdAt': 1788244496000,
            'channelCount': 1,
            'deviceCount': 1,
            'queuedMessageCount': 0,
            'undeliveredEventCount': 1,
            'undeliveredBytes': 10,
          },
        ],
      };
    } else if (path.endsWith('/channels')) {
      body = options.uri.queryParameters['protocolVersion'] == '2'
          ? qualifiedChannelsBody ??
                {
                  'protocolVersion': 2,
                  'deviceGeneration': _deviceGeneration,
                  'capabilityRevision': 7,
                  'channels': [
                    {
                      'gatewayId': 'gateway-one',
                      'channelId': 'child-one',
                      'displayName': 'Child',
                      'archived': false,
                      'home': false,
                      'createdAt': 1788244496000,
                      'parentChannelId': 'root-one',
                    },
                  ],
                }
          : {
              'channels': [
                {
                  'gatewayId': 'gateway /one',
                  'channelId': 'channel /one',
                  'displayName': 'Helper',
                  'archived': false,
                  'home': true,
                  'createdAt': 1788244496000,
                },
              ],
            };
    } else if (path.endsWith('/devices')) {
      status = 201;
      body = options.uri.queryParameters['protocolVersion'] == '2'
          ? {
              'protocolVersion': 2,
              'deviceId': 'device-one',
              'createdAt': 1788244496000,
              'deviceGeneration': _deviceGeneration,
            }
          : {'deviceId': 'device /one', 'createdAt': 1788244496000};
    } else if (path.endsWith('/actions')) {
      status = 201;
      body = {
        'protocolVersion': 2,
        'type': 'message_accepted',
        'gatewayId': 'gateway-one',
        'channelId': 'channel-one',
        'messageId': 'message-one',
        'bufferId': 'buffer-one',
        'eventId': 'event-one',
        'sequence': 1,
      };
    } else if (path.endsWith('/messages')) {
      status = messageStatus;
      final requestBody = options.data as Map<String, Object?>;
      body = status == 201
          ? {
              'gatewayId':
                  options.uri.pathSegments[options.uri.pathSegments.length - 2],
              'channelId': requestBody['channelId'],
              'messageId': requestBody['clientMessageId'],
              'bufferId': 'buffer-id',
              'eventId': 'event-id',
              'sequence': 4,
            }
          : {'error': messageError};
    } else if (path.endsWith('/events')) {
      body = options.uri.queryParameters['protocolVersion'] == '2'
          ? versionedEventPageBody ??
                {
                  'protocolVersion': 2,
                  'kind': 'events',
                  'deviceGeneration': _deviceGeneration,
                  'events': [_v2EventJson(sequence: 1)],
                  'nextCursor': 1,
                }
          : eventPageBody ??
                {
                  'events': [
                    {
                      'eventId': 'event-id',
                      'sequence': 4,
                      'createdAt': 1788244496000,
                      'type': 'message_created',
                      'gatewayId': 'gateway /one',
                      'channelId': 'channel /one',
                      'messageId': 'stable-id',
                      'direction': 'app_to_hermes',
                      'content': 'private text',
                    },
                  ],
                  'nextCursor': 4,
                };
    } else if (path.endsWith('/ack')) {
      body = options.uri.queryParameters['protocolVersion'] == '2'
          ? {
              'protocolVersion': 2,
              'deviceGeneration': _deviceGeneration,
              'throughCursor': 1,
            }
          : {'throughCursor': 4};
    } else {
      status = 204;
      body = const <String, Object?>{};
    }
    return ResponseBody.fromString(
      status == 204 ? '' : jsonEncode(body),
      status,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
        if (messageRetryAfter != null) 'retry-after': [messageRetryAfter!],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

/// Runs [start] while recording every timer it creates, without changing them.
T _recordTimers<T>(List<Timer> timers, T Function() start) => runZoned(
  start,
  zoneSpecification: ZoneSpecification(
    createTimer: (self, parent, zone, duration, callback) {
      final timer = parent.createTimer(zone, duration, callback);
      timers.add(timer);
      return timer;
    },
    createPeriodicTimer: (self, parent, zone, period, callback) {
      final timer = parent.createPeriodicTimer(zone, period, callback);
      timers.add(timer);
      return timer;
    },
  ),
);

/// Moves [clock] from fake time [now] to [target], then drains the event loop.
Future<Duration> _advanceTo(
  ControlledDeadlineClock clock,
  Duration now,
  Duration target,
) async {
  clock.elapse(target - now);
  await pumpEventQueue();
  return target;
}

final class _StreamingEventAdapter implements HttpClientAdapter {
  _StreamingEventAdapter(this.stream, {this.statusCode = 200, this.retryAfter});

  final Stream<Uint8List> stream;
  final int statusCode;
  final String? retryAfter;
  RequestOptions? request;
  int requestCancelCount = 0;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    request = options;
    if (cancelFuture != null) {
      unawaited(
        cancelFuture.then((_) {
          requestCancelCount++;
        }),
      );
    }
    return ResponseBody(
      stream,
      statusCode,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
        if (retryAfter != null) 'retry-after': [retryAfter!],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

final class _ParallelRequestAdapter implements HttpClientAdapter {
  _ParallelRequestAdapter(this.eventStream);

  final Stream<Uint8List> eventStream;
  int eventCancelCount = 0;
  int gatewayCancelCount = 0;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final isEventRequest = options.uri.path.endsWith('/events');
    if (cancelFuture != null) {
      unawaited(
        cancelFuture.then((_) {
          if (isEventRequest) {
            eventCancelCount++;
          } else {
            gatewayCancelCount++;
          }
        }),
      );
    }
    if (isEventRequest) return ResponseBody(eventStream, 200);
    return ResponseBody.fromString(
      jsonEncode({
        'gateways': [
          {
            'gatewayId': 'gateway /one',
            'state': 'active',
            'connected': true,
            'createdAt': 1788244496000,
            'channelCount': 1,
            'deviceCount': 1,
            'queuedMessageCount': 0,
            'undeliveredEventCount': 0,
            'undeliveredBytes': 0,
          },
        ],
      }),
      200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

final class _ManagementAdapter implements HttpClientAdapter {
  _ManagementAdapter({
    this.failureStatus,
    this.failureCode = 'remote_error',
    this.retryAfter,
    this.channelGatewayId = 'gateway /one',
  });

  final int? failureStatus;
  final String failureCode;
  final String? retryAfter;
  final String channelGatewayId;
  final requests = <RequestOptions>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options);
    final failure = failureStatus;
    if (failure != null) {
      return ResponseBody.fromString(
        jsonEncode({'error': failureCode}),
        failure,
        headers: {
          Headers.contentTypeHeader: [Headers.jsonContentType],
          if (retryAfter != null) 'retry-after': [retryAfter!],
        },
      );
    }
    final path = options.uri.path;
    final method = options.method;
    Object? body;
    var status = 200;
    if (path.endsWith('/enrollment-tokens')) {
      status = 201;
      body = {
        'enrollmentToken': 'opaque-enrollment-code',
        'expiresAt': 1788266396,
      };
    } else if (path.endsWith('/gateways')) {
      body = {
        'gateways': [
          {
            'gatewayId': 'gateway /one',
            'state': 'active',
            'connected': true,
            'createdAt': 1788266096000,
            'channelCount': 1,
            'deviceCount': 1,
            'queuedMessageCount': 0,
            'undeliveredEventCount': 0,
            'undeliveredBytes': 0,
          },
        ],
      };
    } else if (path.endsWith('/channels') && method == 'GET') {
      body = {
        'channels': [_managementChannel()],
      };
    } else if (path.endsWith('/channels') && method == 'POST') {
      status = 201;
      body = _managementChannel(
        displayName: (options.data as Map)['displayName'] as String,
      );
    } else if (method == 'PATCH') {
      final data = options.data as Map;
      body = _managementChannel(
        displayName: data['displayName'] as String? ?? 'Helper',
        archived: data['archived'] as bool? ?? false,
      );
    } else {
      status = 204;
    }
    return ResponseBody.fromString(
      status == 204 ? '' : jsonEncode(body),
      status,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  Map<String, Object?> _managementChannel({
    String displayName = 'Helper',
    bool archived = false,
  }) => {
    'gatewayId': channelGatewayId,
    'channelId': 'channel /one',
    'displayName': displayName,
    'archived': archived,
    'home': !archived,
    'createdAt': 1788266096000,
  };

  @override
  void close({bool force = false}) {}
}

final class _SocketConnector implements HermesRelaySocketConnector {
  final uris = <Uri>[];
  final headers = <Map<String, Object>>[];

  @override
  HermesRelayLiveSocket connect({
    required Uri uri,
    required Map<String, Object> headers,
    required Duration connectTimeout,
  }) {
    uris.add(uri);
    this.headers.add(headers);
    return _FakeSocket();
  }
}

final class _FakeSocket implements HermesRelayLiveSocket {
  @override
  Future<void> close() async {}

  @override
  Stream<Object?> get frames => const Stream.empty();

  @override
  Future<void> get ready async {}
}

final class _ControlledConnector implements HermesRelaySocketConnector {
  const _ControlledConnector(this.socket);

  final _ControlledSocket socket;

  @override
  HermesRelayLiveSocket connect({
    required Uri uri,
    required Map<String, Object> headers,
    required Duration connectTimeout,
  }) => socket;
}

final class _ControlledSocket implements HermesRelayLiveSocket {
  _ControlledSocket({this.readyError, this.closeError});

  final Object? readyError;
  final Object? closeError;
  int closeCount = 0;

  @override
  Future<void> close() async {
    closeCount++;
    final error = closeError;
    if (error != null) throw error;
  }

  @override
  Stream<Object?> get frames => const Stream.empty();

  @override
  Future<void> get ready async {
    final error = readyError;
    if (error != null) throw error;
  }
}

final class _FaultAdapter implements HttpClientAdapter {
  _FaultAdapter(this.fault);
  final String fault;
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    if (fault == 'unauthorized') {
      return ResponseBody.fromString(
        '{}',
        401,
        headers: {
          Headers.contentTypeHeader: [Headers.jsonContentType],
        },
      );
    }
    if (fault == 'malformed') {
      return ResponseBody.fromString(
        '{PRIVATE',
        200,
        headers: {
          Headers.contentTypeHeader: [Headers.jsonContentType],
        },
      );
    }
    throw DioException(
      requestOptions: options,
      type: fault == 'timeout'
          ? DioExceptionType.connectionTimeout
          : DioExceptionType.connectionError,
      error: fault == 'dns'
          ? const SocketException('Failed host lookup: PRIVATE')
          : const SocketException(
              'Connection refused',
              osError: OSError('PRIVATE', 111),
            ),
    );
  }

  @override
  void close({bool force = false}) {}
}
