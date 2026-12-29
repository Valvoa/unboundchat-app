// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:flutter_test/flutter_test.dart';
import '../../../helpers/hermes_runtime_fixture.dart';
import 'package:unboundchat/services/hermes/hermes_agent_credentials_client.dart';
import 'package:unboundchat/services/logging/log_event.dart';
import 'package:unboundchat/services/logging/log_fields.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'non-admin credential refusal keeps the enrolled transport reachable',
    () async {
      final f = await runtimeTestFixture();
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      try {
        await f.runtime.start(runtimeTestRoutes);
        final actor = await f.runtime.gateway('gw-vector');
        f.mailbox.refusalOperation = 'agent_credentials_v1';
        f.mailbox.refusalCode = 'credentials_unauthorized_device';
        await expectLater(
          actor.request('agent_credentials_v1', {'command': 'status'}),
          throwsA(isA<AgentCredentialsException>()),
        );
        expect(f.mailbox.closes, 0);
        final protocol = await actor.request('protocol', {
          'maxVersion': 3,
          'accept': <String>[],
        });
        expect(protocol, isNotEmpty);
        expect(logs.join(), contains('credentials_unauthorized_device'));
      } finally {
        AppLogger.instance.clearSessionSink();
        await f.runtime.close();
        await f.db.close();
      }
    },
  );

  test('OAuth result authorization refusal is blocked too', () async {
    final events = <(LogEvent, Map<String, LogValue>)>[];
    final client = HermesAgentCredentialsClient(
      request: (body, {requestId}) async => {
        'command': 'oauth_poll',
        'session': body['session'],
        'state': 'failed',
        'code': 'credentials_unauthorized_device',
      },
      readOpenRouterKey: () async => null,
      requireCurrent: () {},
      encryptedConnectorAvailable: () => true,
      diagnostic: (event, {required fields}) => events.add((event, fields)),
    );
    final result = await client.pollOAuth('0123456789abcdef0123456789abcdef');
    expect(result.failure, AgentCredentialsFailure.unauthorizedDevice);
    expect(events.last.$1.id, 'api.agent_credentials.blocked');
    expect(
      events.last.$2['errorCode']?.encoded,
      'agent_credentials_unauthorized_device',
    );
  });

  test(
    'admin refusal remains visible with a device authorization code',
    () async {
      final events = <(LogEvent, Map<String, LogValue>)>[];
      void record(LogEvent event, {required Map<String, LogValue> fields}) =>
          events.add((event, fields));
      final client = HermesAgentCredentialsClient(
        request: (body, {requestId}) async =>
            throw AgentCredentialsException.remote(
              'credentials_unauthorized_device',
            ),
        readOpenRouterKey: () async => null,
        requireCurrent: () {},
        encryptedConnectorAvailable: () => true,
        diagnostic: record,
      );
      await expectLater(
        client.status(),
        throwsA(
          isA<AgentCredentialsException>().having(
            (e) => e.failure,
            'refusal',
            AgentCredentialsFailure.unauthorizedDevice,
          ),
        ),
      );
      recordAgentCredentialsReply(
        {'code': 'credentials_unauthorized_device'},
        remoteError: true,
        diagnostic: record,
      );
      final terminal = events
          .where((e) => e.$2.containsKey('errorCode'))
          .toList();
      expect(terminal, hasLength(2));
      for (final event in terminal) {
        expect(event.$1.id, 'api.agent_credentials.blocked');
        expect(
          event.$2['errorCode']?.encoded,
          'agent_credentials_unauthorized_device',
        );
        expect(event.$2['reason']?.encoded, 'unauthorized_device');
        expect(
          event.$2['connectorCode']?.encoded,
          'credentials_unauthorized_device',
        );
      }
    },
  );
}
