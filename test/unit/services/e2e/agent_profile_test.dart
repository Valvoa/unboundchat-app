// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/e2e/data/agent_profile_provider.dart';
import 'package:unboundchat/features/e2e/data/e2e_gateway_providers.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway_store.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_payload.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

const _binding = 'gw-vector';
const _identity = LocalDataIdentity.guest();
Map<String, dynamic> _profile() => const AgentProfile(
  engine: AgentEngineKind.openclaw,
  displayName: 'PRIVATE-DISPLAY-CANARY',
  state: AgentProfileState.approvalRequired,
  approvalRequestId: 'PRIVATE_APPROVAL_CANARY',
  capabilities: AgentCapabilities.openclaw,
  maxUploadBytes: 1024,
).toJson();
HermesE2eGatewayStore _store() =>
    HermesE2eGatewayStore(identity: _identity, requireCurrent: () {});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(
    () => FlutterSecureStorage.setMockInitialValues({
      'unboundchat.guest.e2e_gateways_v1': jsonEncode({
        _binding: {
          'mode': 'e2e_v1',
          'url': 'wss://mailbox.example/e2e/v1',
          'routing': 'hosted',
        },
      }),
    }),
  );

  test(
    'EXACT profile validates nested fields, bounds and refuses controls with safe logs',
    () {
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final good = _profile();
      expect(AgentProfile.fromJson(good).toJson(), good);
      for (final patch in <Map<String, dynamic>>[
        {'extra': true},
        {'v': 2},
        {'displayName': 'x' * 81},
        {'displayName': 'private\nname'},
        {'displayName': 'private\u0085name'},
        {'engineVersion': '1 2'},
        {'engineVersion': 'x' * 41},
        {'approval': null},
        {
          'approval': {'requestId': 'x' * 129},
        },
        {
          'approval': {'requestId': 'id\n'},
        },
        {
          'approval': {'requestId': 'id', 'extra': false},
        },
        {
          'capabilities': {...AgentCapabilities.openclaw.toJson(), 'branch': 1},
        },
        {
          'capabilities': {
            ...AgentCapabilities.openclaw.toJson(),
            'extra': false,
          },
        },
        {
          'limits': {'maxUploadBytes': 1.5},
        },
        {
          'limits': {'maxUploadBytes': 1, 'extra': false},
        },
      ]) {
        expect(
          () => AgentProfile.fromJson({...good, ...patch}),
          throwsFormatException,
        );
      }
      expect(lines, hasLength(15));
      expect(
        lines.every((line) => line.contains('errorCode=agent_profile_invalid')),
        isTrue,
      );
      expect(lines.join(), isNot(contains('PRIVATE-DISPLAY-CANARY')));
      expect(lines.join(), isNot(contains('PRIVATE_APPROVAL_CANARY')));
      expect(
        AgentProfile.fromJson({
          ...good,
          'displayName': '😀' * 80,
        }).displayName!.runes,
        hasLength(80),
      );
    },
  );

  test(
    'only connector-signed results, null correlation only for unsolicited profile, request scope null',
    () {
      final payload = <String, dynamic>{
        'kind': 'app_v3',
        'operation': 'agent_profile_v1_result',
        'request_id': null,
        'scope': null,
        'body': _profile(),
        'preview': null,
      };
      void validate(Map<String, dynamic> p, [String sender = 'connector']) =>
          validateHermesE2ePayload(
            p,
            sender: sender,
            endpoint: 'phone',
            connector: 'connector',
            binding: _binding,
          );
      validate(payload);
      expect(() => validate(payload, 'another-device'), throwsFormatException);
      expect(
        () => validate({...payload, 'preview': 'text'}),
        throwsFormatException,
      );
      expect(
        () => validate({...payload, 'operation': 'history_import_v1_result'}),
        throwsFormatException,
      );
      final get = {
        ...payload,
        'operation': 'agent_profile_v1',
        'request_id': 'ab' * 16,
        'body': {'command': 'get'},
      };
      validate(get, 'phone');
      expect(
        () => validate({
          ...get,
          'body': {'command': 'get', 'extra': false},
        }, 'phone'),
        throwsFormatException,
      );
      expect(
        () => validate({
          ...get,
          'scope': {'unexpected': true},
        }, 'phone'),
        throwsFormatException,
      );
    },
  );

  test(
    'verified registry profile survives restart and updates its independent provider',
    () async {
      final container = ProviderContainer(
        overrides: [hermesE2eGatewayStoreProvider.overrideWithValue(_store())],
      );
      addTearDown(container.dispose);
      final subscription = container.listen(agentProfilesProvider, (_, _) {});
      addTearDown(subscription.close);
      await container.read(agentProfilesProvider.future);
      expect(
        container.read(agentProfileProvider(_binding)).capabilities.toJson(),
        AgentCapabilities.hermes.toJson(),
      );
      final next = AgentProfile.fromJson(_profile());
      await _store().saveAgentProfile(_binding, next);
      final observed = await _store().watchAgentProfiles().first;
      expect(observed[_binding]!.toJson(), next.toJson());
      final restarted = _store();
      expect(
        (await restarted.gateways())[_binding]['agentProfile'],
        next.toJson(),
      );
      await pumpEventQueue();
      expect(
        container.read(agentProfileProvider(_binding)).engine,
        AgentEngineKind.openclaw,
      );
      expect(
        container
            .read(agentProfileProvider(_binding))
            .capabilities
            .toJson()
            .values,
        everyElement(false),
      );
    },
  );

  test('profile stream errors remain visible and log a safe code', () async {
    FlutterSecureStorage.setMockInitialValues({
      'unboundchat.guest.e2e_gateways_v1': 'PRIVATE-BROKEN-JSON',
    });
    final lines = <String>[];
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [hermesE2eGatewayStoreProvider.overrideWithValue(_store())],
    );
    addTearDown(container.dispose);
    final subscription = container.listen(agentProfilesProvider, (_, _) {});
    addTearDown(subscription.close);
    await expectLater(
      container
          .read(agentProfilesProvider.future)
          .timeout(const Duration(seconds: 10)),
      throwsFormatException,
    );
    expect(
      () => container.read(agentProfileProvider(_binding)),
      throwsA(anything),
    );
    expect(lines.join(), contains('errorCode=agent_profile_read_failed'));
    expect(lines.join(), isNot(contains('PRIVATE-BROKEN-JSON')));
  });

  test(
    'Dart accepts the real connector encrypted profile reply bytes',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'agent-profile-bridge-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final fixture = protocolMap(
        jsonDecode(
          File('test/fixtures/protocol/e2e-v1.json').readAsStringSync(),
        ),
      );
      final list = protocolMap(fixture['list']);
      final phone = list['body']['devices'][0];
      final signing = await Ed25519().newKeyPairFromSeed(
        unhex(fixture['keys']['devices'][0]['sign_seed']),
      );
      final protocol = ProtocolClient(
        store: SecureProtocolStore(
          identity: _identity,
          binding: _binding,
          requireCurrent: () {},
        ),
        endpoint: phone['id'] as String,
        recipientKey: await HpkeRecipient.fromSeed(
          unhex(fixture['keys']['devices'][0]['enc_seed']),
        ),
        sign: (bytes) => Ed25519().sign(bytes, keyPair: signing),
        validatePayload: (p, sender) => validateHermesE2ePayload(
          p,
          sender: sender,
          endpoint: phone['id'] as String,
          connector: list['body']['connector']['id'] as String,
          binding: _binding,
        ),
      );
      await protocol.installList(list, list['body']['owner_key'] as String);
      final process = await Process.start('bun', [
        'connector/test/e2e-layer/agent-profile-bridge.ts',
      ]);
      final errors = process.stderr.transform(utf8.decoder).join();
      addTearDown(() async {
        await process.stdin.close();
        process.kill();
        await process.exitCode;
      });
      final replies = StreamIterator(
        process.stdout.transform(utf8.decoder).transform(const LineSplitter()),
      );
      addTearDown(replies.cancel);
      process.stdin.writeln(
        jsonEncode({
          'fixture': fixture,
          'directory': directory.path,
          'scope': {
            'deviceId': '11111111-1111-4111-8111-111111111111',
            'deviceGeneration': '22222222-2222-4222-8222-222222222222',
            'capabilityRevision': 1,
          },
        }),
      );
      expect(await replies.moveNext(), isTrue);
      expect(jsonDecode(replies.current), {'ready': true});
      final wire = await protocol.queue({
        'kind': 'app_v3',
        'operation': 'agent_profile_v1',
        'request_id': 'ab' * 16,
        'scope': null,
        'body': {'command': 'get'},
        'preview': null,
      }, now: 1);
      process.stdin.writeln(jsonEncode({'envelope': parseCanonical(wire)}));
      expect(await replies.moveNext(), isTrue);
      final response = protocolMap(jsonDecode(replies.current));
      final payload = await protocol.receive(
        canonical((response['envelopes'] as List).single),
      );
      expect(payload!['operation'], 'agent_profile_v1_result');
      final profile = AgentProfile.fromJson(protocolMap(payload['body']));
      expect(profile.engine, AgentEngineKind.openclaw);
      expect(profile.label, 'OpenClaw');
      expect(profile.capabilities.toJson().values, everyElement(false));
      await process.stdin.close();
      expect(await process.exitCode, 0, reason: await errors);
    },
  );
}
