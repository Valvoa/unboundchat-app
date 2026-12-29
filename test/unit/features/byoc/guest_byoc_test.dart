// SPDX-License-Identifier: MIT
import 'dart:io';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/byoc/data/account_provisioning_store.dart';
import 'package:unboundchat/features/byoc/data/byoc_setup_controller.dart';
import 'package:unboundchat/features/byoc/data/byoc_setup_providers.dart';
import 'package:unboundchat/features/byoc/data/byoc_release_pins.dart';
import 'package:unboundchat/features/byoc/domain/byoc_setup.dart';
import 'package:unboundchat/services/byoc/boot_admission.dart';
import 'package:unboundchat/services/byoc/boot_admission_providers.dart';
import 'package:unboundchat/services/byoc/boot_pairing_coordinator.dart';
import 'package:unboundchat/services/byoc/byoc_models.dart';
import 'package:unboundchat/services/byoc/provisioning_state.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import 'fixtures.dart';
import '../../services/byoc/provider_fixtures.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.path);
  final String path;
  @override
  Future<String?> getApplicationSupportPath() async => path;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  Future<Directory> root() async {
    final directory = await Directory('build').createTemp('guest-byoc-');
    final old = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(directory.absolute.path);
    addTearDown(() async {
      PathProviderPlatform.instance = old;
      await directory.delete(recursive: true);
    });
    return directory;
  }

  for (final failure in [
    BootAdmissionFailure.disabled,
    BootAdmissionFailure.networkQuota,
    BootAdmissionFailure.deviceQuota,
    BootAdmissionFailure.globalQuota,
  ]) {
    for (final rejectedOperation in ['grant', 'reserve']) {
      test(
        '${failure.code} at $rejectedOperation refuses Guest setup before any VM purchase',
        () async {
          await root();
          final lines = <String>[];
          AppLogger.instance.installSessionSink(lines.add);
          addTearDown(AppLogger.instance.clearSessionSink);
          final adapter = FixtureAdapter((request) {
            final operation =
                (jsonDecode(request.data as String) as Map)['operation'];
            if (operation == 'grant' && rejectedOperation == 'reserve') {
              return reply({
                'type': 'boot_grant',
                'grant': '31' * 32,
                'candidate_token': '32' * 32,
              });
            }
            return reply({
              'error': failure.code,
            }, status: failure == BootAdmissionFailure.disabled ? 403 : 429);
          });
          final container = ProviderContainer(
            overrides: [
              guestAdmissionEnabledProvider.overrideWithValue(true),
              byocReleasePinsProvider.overrideWithValue(
                ByocReleasePins(
                  connectorVersion: '1.2.3',
                  connectorSha256: 'a' * 64,
                  hermesCommit: 'b' * 40,
                ),
              ),
              hermesRelayBaseUriProvider.overrideWithValue(
                Uri.parse('https://mailbox.example'),
              ),
              bootMailboxFactoryProvider.overrideWithValue(
                (token, admission) => ByocBootMailbox(
                  token,
                  admission: admission,
                  adapter: adapter,
                ),
              ),
            ],
          );
          addTearDown(container.dispose);
          container
              .read(localDataPartitionAccessProvider.notifier)
              .setAccess(LocalDataPartitionAccess.ready);
          final bindings = container.read(byocSetupBindingsProvider);
          final fixture = SetupFixture();
          final controller = ByocSetupController(
            store: bindings.store,
            clients: {CloudChoice.hetzner: fixture.cloud},
            tokens: fixture.tokens,
            modelStore: fixture.modelStore,
            credentialsForGateway: (_) => fixture.credentials,
            reachability: bindings.reachability,
            bootstrap: bindings.bootstrap,
          );
          addTearDown(controller.dispose);
          await controller.initialize();
          controller.choose(CloudChoice.hetzner);
          await controller.validateToken(
            'provider-token-canary',
            remember: false,
          );
          await chooseFixtureModel(controller);
          await controller.confirmCreate(confirmed: true);
          expect(fixture.cloud.serverCreates, 0);
          expect(controller.failure, isNotNull);
          expect(
            adapter.requests,
            hasLength(rejectedOperation == 'grant' ? 1 : 3),
          );
          expect(
            adapter.requests.map(
              (r) => (jsonDecode(r.data as String) as Map)['operation'],
            ),
            rejectedOperation == 'grant'
                ? ['grant']
                : ['grant', 'reserve', 'cancel'],
          );
          final admissions = adapter.requests.where(
            (r) => r.headers.containsKey('X-Unbound-Boot-Proof'),
          );
          expect(admissions, hasLength(rejectedOperation == 'grant' ? 1 : 2));
          for (final admission in admissions) {
            expect(admission.headers['authorization'], isNull);
          }
          expect(
            lines.any(
              (l) =>
                  l.contains('operation=byoc_create') &&
                  l.contains('errorCode=${failure.code}'),
            ),
            isTrue,
          );
          for (final secret in [
            'provider-token-canary',
            'mailbox.example',
            ...admissions.map(
              (r) => r.headers['X-Unbound-Boot-Proof'] as String,
            ),
          ]) {
            expect(lines.join(), isNot(contains(secret)));
          }
        },
      );
    }
  }

  test(
    'Guest entry appears only after protected device identity is available',
    () async {
      final pins = ByocReleasePins(
        connectorVersion: '1.2.3',
        connectorSha256: 'a' * 64,
        hermesCommit: 'b' * 40,
      );
      final container = ProviderContainer(
        overrides: [
          guestAdmissionEnabledProvider.overrideWithValue(true),
          byocReleasePinsProvider.overrideWithValue(pins),
          hermesRelayBaseUriProvider.overrideWithValue(
            Uri.parse('https://mailbox.example'),
          ),
        ],
      );
      addTearDown(container.dispose);
      container
          .read(localDataPartitionAccessProvider.notifier)
          .setAccess(LocalDataPartitionAccess.ready);
      expect(container.read(byocEntryPinsProvider), isNull);
      expect(
        await container.read(bootAdmissionKeyAvailableProvider.future),
        isTrue,
      );
      expect(container.read(byocEntryPinsProvider), same(pins));
      container
          .read(localDataPartitionAccessProvider.notifier)
          .setAccess(LocalDataPartitionAccess.switching);
      expect(container.read(byocEntryPinsProvider), isNull);
    },
  );

  for (final choice in CloudChoice.values) {
    for (final phase in [
      ProvisioningPhase.planned,
      ProvisioningPhase.creatingServer,
      ProvisioningPhase.cancelling,
    ]) {
      test('Guest ${choice.name} reopens and recovers ${phase.name}', () async {
        final directory = await root();
        AccountProvisioningStore store(LocalDataIdentity identity) =>
            AccountProvisioningStore(
              identity: identity,
              requireCurrent: () {},
              supportDirectory: () async => directory,
            );
        final guest = store(const LocalDataIdentity.guest());
        final fixture = SetupFixture();
        final cloud = choice == CloudChoice.hetzner
            ? fixture.cloud
            : fixture.ocean;
        fixture.tokens.values[choice] = 'fake-token';
        final state = ProvisioningState(
          plan: ProvisioningPlan(
            operationId: '0123456789abcdef',
            provider: cloud.provider,
            location: 'fsn1',
            serverType: 'cx23',
            image: 'ubuntu-24.04',
          ),
          phase: phase,
          firewallId: phase == ProvisioningPhase.planned
              ? null
              : choice == CloudChoice.hetzner
              ? '7'
              : '12345678-1234-1234-1234-123456789abc',
          serverId: phase == ProvisioningPhase.cancelling ? '42' : null,
        );
        if (phase != ProvisioningPhase.planned) {
          cloud.server = const CloudServer('42', CloudServerStatus.running);
        }
        await guest.exclusive(() => guest.save(state));
        final reopened = store(const LocalDataIdentity.guest());
        final controller = fixture.controller(progressStore: reopened);
        addTearDown(controller.dispose);
        await controller.initialize();
        if (phase != ProvisioningPhase.cancelling) {
          if (controller.needsToken) {
            await controller.validateToken('fake-token', remember: false);
          }
          if (phase == ProvisioningPhase.planned) {
            await controller.confirmCreate(confirmed: true);
          } else {
            await controller.resume();
          }
          expect(
            (await reopened.exclusive(reopened.read))!.phase,
            ProvisioningPhase.done,
          );
          expect(
            cloud.serverCreates,
            phase == ProvisioningPhase.planned ? 1 : 0,
          );
        } else {
          expect(
            (await reopened.exclusive(reopened.read))!.phase,
            ProvisioningPhase.cancelled,
          );
          expect(cloud.deletes, 1);
        }
        final account = store(LocalDataIdentity.authenticated('account-a'));
        expect(await account.exclusive(account.read), isNull);
      });
    }
  }
}
