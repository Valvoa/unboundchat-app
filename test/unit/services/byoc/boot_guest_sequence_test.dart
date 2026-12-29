// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/e2e/application/boot_pairing_actions.dart';
import 'package:unboundchat/services/byoc/boot_admission.dart';
import 'package:unboundchat/services/byoc/boot_pairing_coordinator.dart';
import 'package:unboundchat/services/byoc/byoc_models.dart';
import 'package:unboundchat/services/byoc/cloud_init_renderer.dart';
import 'package:unboundchat/services/byoc/provisioning_state.dart';
import 'package:unboundchat/services/e2e/device_key_store.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';

import '../../../helpers/deployment_fixtures.dart';
import 'provider_fixtures.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    BackendBuildProfile.debugSelectedOverride = DeploymentFixtures.production;
  });
  tearDown(() => BackendBuildProfile.debugSelectedOverride = null);

  for (final provider in ByocProvider.values) {
    for (final guest in [true, false]) {
      test(
        '${provider.name} bootstrap sends grant then reserve (Guest=$guest)',
        () async {
          final plan = ProvisioningPlan(
            operationId: 'ab' * 16,
            provider: provider,
            location: 'test-location',
            serverType: 'test-type',
            image: 'ubuntu-24.04',
          );
          final binding = 'gw-byoc-${plan.operationId}';
          SecureProtocolStore store(ProtocolRecord record) =>
              SecureProtocolStore(
                identity: const LocalDataIdentity.guest(),
                binding: binding,
                record: record,
                requireCurrent: () {},
              );
          final owner = BootPairingActions(
            store: store(ProtocolRecord.state),
            keys: BindingKeys(store(ProtocolRecord.authority)),
            now: () => DateTime.now().millisecondsSinceEpoch,
          );
          final frames = <Map<String, dynamic>>[];
          final proofs = <Map<String, dynamic>>[];
          final adapter = FixtureAdapter((request) {
            frames.add(protocolMap(jsonDecode(request.data as String)));
            expect(request.uri.queryParameters, {'binding': binding});
            if (guest) {
              expect(request.headers.containsKey('authorization'), isFalse);
              proofs.add(
                protocolMap(
                  parseCanonical(
                    base64Url.decode(
                      base64Url.normalize(
                        request.headers['X-Unbound-Boot-Proof'] as String,
                      ),
                    ),
                  ),
                ),
              );
            } else {
              expect(
                request.headers['authorization'],
                'Bearer synthetic-account',
              );
              expect(
                request.headers.containsKey('X-Unbound-Boot-Proof'),
                isFalse,
              );
            }
            return reply(
              frames.last['operation'] == 'grant'
                  ? {
                      'type': 'boot_grant',
                      'grant': '31' * 32,
                      'candidate_token': '32' * 32,
                    }
                  : {'type': 'reserved'},
            );
          });
          final mailbox = ByocBootMailbox(
            () async => guest ? null : 'synthetic-account',
            admission: BootAdmission(
              keys: DeviceKeyStore(identity: const LocalDataIdentity.guest()),
              origin: Uri.parse('https://mailbox.example'),
            ),
            adapter: adapter,
          );
          addTearDown(mailbox.retire);
          final coordinator = BootPairingCoordinator(
            ownerForPlan: (_) => owner,
            mailbox: mailbox.request,
            onPaired: (_, _) async =>
                fail('Unexpected pairing during bootstrap'),
          );
          final output = await coordinator.bootstrap(
            plan,
            CloudInitParameters(
              connectorVersion: '1.2.3',
              connectorSha256: 'aa' * 32,
              hermesCommit: 'bb' * 20,
              profileName: 'test-agent',
            ),
            'wss://mailbox.example/e2e/v1',
            provider == ByocProvider.hetzner ? 32 * 1024 : 64 * 1024,
          );
          expect(frames.map((f) => f['operation']), ['grant', 'reserve']);
          final granted = protocolMap(frames[0]['body']);
          final reserved = protocolMap(frames[1]['body']);
          expect(reserved, {...granted, 'grant': '31' * 32});
          expect(granted.containsKey('secret'), isFalse);
          expect(granted['setup']['provider'], provider.name);
          expect(output, contains('"candidate_token":"${'32' * 32}"'));
          if (guest) {
            expect(proofs[0]['admission_key'], proofs[1]['admission_key']);
            expect(proofs[0]['nonce'], isNot(proofs[1]['nonce']));
            for (var i = 0; i < proofs.length; i++) {
              final proof = proofs[i];
              expect(
                proof['body_sha256'],
                hex(
                  await sha256(utf8.encode(adapter.requests[i].data as String)),
                ),
              );
              final unsigned = Map<String, dynamic>.of(proof)
                ..remove('signature');
              expect(
                await verifySignature(proof['admission_key'], [
                  ...domain('boot-admission'),
                  ...canonical(unsigned),
                ], proof['signature']),
                isTrue,
              );
            }
          }
        },
      );
    }
  }
}
