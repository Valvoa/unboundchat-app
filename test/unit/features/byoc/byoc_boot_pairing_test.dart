// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yaml/yaml.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/byoc/data/byoc_setup_controller.dart';
import 'package:unboundchat/features/byoc/domain/byoc_setup.dart';
import 'package:unboundchat/features/e2e/application/boot_pairing_actions.dart';
import 'package:unboundchat/features/e2e/domain/boot_pairing_protocol.dart';
import 'package:unboundchat/services/byoc/boot_pairing_coordinator.dart';
import 'package:unboundchat/services/byoc/byoc_models.dart';
import 'package:unboundchat/services/byoc/provisioning_state.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway_store.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import 'fixtures.dart';
import 'package:dio/dio.dart';
import '../../services/byoc/provider_fixtures.dart' show FixtureAdapter;
import '../../services/byoc/cloud_init_renderer_test.dart' show sample;

class _BootCloud extends FakeCloud {
  _BootCloud(super.provider);
  String? userData;
  @override
  Future<CloudServer> createServer(String token, CloudCreateRequest request) {
    userData = request.userData;
    return super.createServer(token, request);
  }
}

Future<Map<String, dynamic>> _duplicateCandidate(
  Map<String, dynamic> input,
  int now,
) async {
  final setup = protocolMap(input['setup']);
  final keys = BindingKeys(
    SecureProtocolStore(
      identity: const LocalDataIdentity.guest(),
      binding: '${setup['binding']}-attacker',
      record: ProtocolRecord.authority,
      requireCurrent: () {},
    ),
  );
  final connector = {...await keys.create(), 'id': setup['device']['id']};
  final payload = {
    'kind': 'boot_pairing_v1',
    'operation': 'announce',
    'body': {
      'transcript': {
        'setup': setup,
        'server_id': '42',
        'connector': connector,
        'connector_nonce': 'ab' * 32,
      },
      'connector_proof': '00' * 32,
      'connector_signature': '00' * 64,
    },
  };
  final encoded = canonical(payload);
  var bucket = 1024;
  while (bucket < encoded.length + 4) {
    bucket *= 2;
  }
  final header = {
    'v': 1,
    'mode': 'e2e_v1',
    'binding': setup['binding'],
    'epoch': 1,
    'sender': connector['id'],
    'seq': 1,
    'id': hex(randomBytes(16)),
    'time': now,
    'notify_class': 'silent',
    'bucket': bucket,
    'nonce': hex(randomBytes(12)),
    'recipients': [
      {'id': setup['device']['id'], 'key_id': setup['device']['key_id']},
    ],
  };
  // Seal at the crypto boundary: buildEnvelope rightly refuses ambiguous IDs.
  final key = Uint8List.fromList(randomBytes(32));
  final plain = Uint8List(bucket)
    ..setAll(0, u32(encoded.length))
    ..setAll(4, encoded);
  try {
    final wrap = await hpkeSeal(
      unhex(setup['device']['enc_key']),
      [...domain('wrap'), ...await sha256(canonical(header))],
      canonical({'header': header, 'recipient': connector['id']}),
      key,
    );
    final unsigned = {
      'header': header,
      'wraps': [
        {'id': connector['id'], 'enc': hex(wrap.enc), 'ct': hex(wrap.ct)},
      ],
      'ciphertext': hex(
        await aesSeal(
          key,
          unhex(header['nonce'] as String),
          canonical(header),
          plain,
        ),
      ),
    };
    return {
      'connector': connector,
      'envelope': {
        ...unsigned,
        'signature': hex(
          (await keys.sign([
            ...domain('envelope'),
            ...canonical(unsigned),
          ])).bytes,
        ),
      },
    };
  } finally {
    key.fillRange(0, key.length, 0);
    plain.fillRange(0, plain.length, 0);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  for (final (token, problem, code) in [
    ('quota_exceeded', SetupProblem.agentLimitReached, 'boot_quota_exceeded'),
    ('guest_quota_device', SetupProblem.guestQuotaDevice, 'guest_quota_device'),
    (
      'guest_quota_network',
      SetupProblem.guestQuotaNetwork,
      'guest_quota_network',
    ),
    ('guest_quota_global', SetupProblem.guestQuotaGlobal, 'guest_quota_global'),
  ]) {
    test(
      'admission refusal $token keeps outcome before cloud creation',
      () async {
        final fixture = SetupFixture();
        final box = ByocBootMailbox(
          () async => 'fake-admission',
          adapter: FixtureAdapter(
            (_) => ResponseBody.fromString(jsonEncode({'error': token}), 429),
          ),
        );
        addTearDown(box.retire);
        final coordinator = BootPairingCoordinator(
          ownerForPlan: (plan) {
            SecureProtocolStore store(ProtocolRecord record) =>
                SecureProtocolStore(
                  identity: const LocalDataIdentity.guest(),
                  binding: 'gw-byoc-${plan.operationId}',
                  record: record,
                  requireCurrent: () {},
                );
            return BootPairingActions(
              store: store(ProtocolRecord.state),
              keys: BindingKeys(store(ProtocolRecord.authority)),
              now: () => DateTime.now().millisecondsSinceEpoch,
            );
          },
          mailbox: box.request,
          onPaired: (_, _) async {},
        );
        final controller = ByocSetupController(
          store: fixture.store,
          clients: {CloudChoice.hetzner: fixture.cloud},
          tokens: fixture.tokens,
          reachability: coordinator,
          bootstrap: (plan, limit) => coordinator.bootstrap(
            plan,
            sample(profile: 'marko-agent'),
            'wss://mailbox.example/e2e/v1',
            limit,
          ),
        );
        addTearDown(controller.dispose);
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        await controller.initialize();
        controller.choose(CloudChoice.hetzner);
        await controller.validateToken('private-cloud-token', remember: false);
        await chooseFixtureModel(controller);
        await controller.confirmCreate(confirmed: true);
        expect(controller.failure, problem);
        expect(fixture.cloud.serverCreates, 0);
        expect(
          logs,
          contains(
            allOf(
              contains('operation=byoc_outcome'),
              contains('errorCode=$code'),
              contains('relayError=$token'),
              contains('errorRuntimeType='),
            ),
          ),
        );
        expect(logs.join(), isNot(contains('private-cloud-token')));
      },
    );
  }
  for (final (choice, duplicate) in [
    for (final choice in CloudChoice.values) (choice, false),
    (CloudChoice.hetzner, true),
  ]) {
    test(
      duplicate
          ? 'duplicate device ID candidate is rejected and the loop pairs the real VM'
          : '${choice.name} fake cloud reaches done with a real E2E boot receipt and saved agent',
      () async {
        final now = DateTime.now().millisecondsSinceEpoch;
        final cloud = _BootCloud(
          choice == CloudChoice.hetzner
              ? ByocProvider.hetzner
              : ByocProvider.digitalOcean,
        );
        final journal = MemoryProgress(), tokens = MemoryTokens();
        final records = <String, BootPairingActions>{};
        BootPairingActions owner(ProvisioningPlan plan) =>
            records.putIfAbsent(plan.operationId, () {
              final binding = 'gw-byoc-${plan.operationId}';
              SecureProtocolStore state([
                ProtocolRecord record = ProtocolRecord.state,
              ]) => SecureProtocolStore(
                identity: const LocalDataIdentity.guest(),
                binding: binding,
                record: record,
                requireCurrent: () {},
              );
              return BootPairingActions(
                store: state(),
                keys: BindingKeys(state(ProtocolRecord.authority)),
                now: () => now,
              );
            });
        final dir = await Directory('build/p9-checks').create(recursive: true);
        final run = await dir.createTemp('fake-cloud-');
        addTearDown(() => run.delete(recursive: true));
        Map<String, dynamic>? input, announcement, junk, receipt;
        var rejections = 0;
        Future<Map<String, dynamic>> bridge(
          Map<String, dynamic> server, {
          Map<String, dynamic>? commit,
          bool badCiphertext = false,
        }) async {
          final child = await Process.start('bun', [
            'connector/test/boot-pairing-bridge.ts',
          ]);
          final output = utf8.decoder.bind(child.stdout).join(),
              errors = utf8.decoder.bind(child.stderr).join();
          child.stdin.write(
            jsonEncode({
              'directory': run.path,
              'input': input,
              'server': server,
              'now': now,
              'commit': ?commit,
              'junk': badCiphertext
                  ? (choice == CloudChoice.hetzner ? 'wrap' : 'ciphertext')
                  : false,
            }),
          );
          await child.stdin.close();
          expect(await child.exitCode, 0, reason: await errors);
          return protocolMap(jsonDecode(await output));
        }

        final gateways = HermesE2eGatewayStore(
          identity: const LocalDataIdentity.guest(),
          requireCurrent: () {},
        );
        final coordinator = BootPairingCoordinator(
          ownerForPlan: owner,
          pollInterval: Duration.zero,
          mailbox: (url, binding, operation, body) async {
            if (operation == 'grant') {
              return {
                'type': 'boot_grant',
                'grant': '31' * 32,
                'candidate_token': '32' * 32,
              };
            }
            if (operation == 'reserve') return {'type': 'reserved'};
            if (operation == 'server') {
              final config = loadYaml(cloud.userData!) as YamlMap;
              final files = (config['write_files'] as YamlList).cast<YamlMap>();
              input = protocolMap(
                jsonDecode(
                  files.singleWhere(
                        (f) =>
                            (f['path'] as String).endsWith('/boot-pair.json'),
                      )['content']
                      as String,
                ),
              );
              announcement = await bridge(body);
              junk = duplicate
                  ? await _duplicateCandidate(input!, now)
                  : await bridge(body, badCiphertext: true);
              return {'type': 'server_bound'};
            }
            if (operation == 'poll') {
              return {
                'type': 'boot_state',
                'candidates': [if (rejections == 0) junk, announcement],
                'receipt': receipt,
              };
            }
            if (operation == 'reject') {
              final expected = {
                'candidate_hash': hex(await sha256(canonical(junk))),
              };
              expect(body['candidate_hash'], expected['candidate_hash']);
              expect(
                await verifySignature(input!['setup']['device']['sign_key'], [
                  ...domain('boot-reject'),
                  ...canonical(expected),
                ], body['signature']),
                isTrue,
              );
              rejections++;
              return {'type': 'rejected'};
            }
            if (operation == 'select') {
              receipt = protocolMap(
                (await bridge(
                  {},
                  commit: protocolMap(body['envelope']),
                ))['envelope'],
              );
              return {'type': 'selected'};
            }
            throw StateError('Unexpected fake mailbox operation');
          },
          onPaired: (plan, pairing) async {
            await gateways.paired(
              owner(plan).store,
              url: 'wss://mailbox.example/e2e/v1',
              routing: 'hosted',
            );
          },
        );
        final controller = ByocSetupController(
          store: journal,
          clients: {choice: cloud},
          tokens: tokens,
          modelStore: MemoryModelStore(),
          credentialsForGateway: (_) => SetupFixture().credentials,
          reachability: coordinator,
          bootstrap: (plan, limit) => coordinator.bootstrap(
            plan,
            sample(profile: 'marko-agent'),
            'wss://mailbox.example/e2e/v1',
            limit,
          ),
        );
        addTearDown(controller.dispose);
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        await controller.initialize();
        controller.choose(choice);
        await controller.validateToken('fake-cloud-token', remember: false);
        await chooseFixtureModel(controller);
        await controller.confirmCreate(confirmed: true);
        expect(controller.failure, isNull);
        expect(controller.stage, SetupStage.done);
        expect(cloud.serverCreates, 1);
        expect(rejections, 1);
        if (duplicate) {
          final candidate = protocolMap(junk!['envelope']);
          final setup = protocolMap(input!['setup']);
          final t = {'setup': setup, 'connector': junk!['connector']};
          checkEnvelope(candidate, {'body': bootListBody(t)});
          expect(candidate['header']['sender'], setup['device']['id']);
          expect(
            junk!['connector']['sign_key'],
            isNot(setup['device']['sign_key']),
          );
          expect(
            logs.any(
              (line) =>
                  line.contains('boot_select') &&
                  line.contains('candidate_rejected') &&
                  line.contains('FormatException'),
            ),
            isTrue,
          );
        }
        final saved = await gateways.gateways();
        expect(saved.keys, ['gw-byoc-${journal.state!.plan.operationId}']);
        expect(
          logs.any(
            (line) => line.contains('boot_finish') && line.contains('ok'),
          ),
          isTrue,
        );
        expect(logs.join('\n'), isNot(contains(input!['secret'])));
        expect(
          logs.any(
            (line) =>
                line.contains('boot_candidate') &&
                line.contains('candidate_rejected') &&
                line.contains('byoc_state_conflict'),
          ),
          isTrue,
        );
        expect(logs.join('\n'), isNot(contains('fake-cloud-token')));
        expect(
          jsonEncode(journal.state!.toJson()),
          isNot(contains(input!['secret'])),
        );
        await controller.resume();
        expect(cloud.serverCreates, 1);
      },
    );
  }
}
