// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/byoc/data/account_provisioning_store.dart';
import 'package:unboundchat/features/byoc/data/byoc_setup_providers.dart';
import 'package:unboundchat/features/byoc/data/byoc_setup_controller.dart';
import 'package:unboundchat/features/byoc/domain/byoc_setup.dart';
import 'package:unboundchat/services/byoc/byoc_models.dart';
import 'package:unboundchat/services/byoc/provisioning_state.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import 'fixtures.dart';

void main() {
  late List<String> logs;
  setUp(() {
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
  });
  tearDown(AppLogger.instance.clearSessionSink);

  test(
    'Guest journal creates and reopens independently of an account',
    () async {
      final root = await Directory('build').createTemp('guest-journal-');
      addTearDown(() => root.delete(recursive: true));
      AccountProvisioningStore store(LocalDataIdentity identity) =>
          AccountProvisioningStore(
            identity: identity,
            requireCurrent: () {},
            supportDirectory: () async => root,
          );
      final guest = store(const LocalDataIdentity.guest());
      final state = ProvisioningState(
        plan: ProvisioningPlan(
          operationId: '0123456789abcdef',
          provider: ByocProvider.hetzner,
          location: 'fsn1',
          serverType: 'cx23',
          image: 'ubuntu-24.04',
        ),
      );
      await guest.exclusive(() => guest.save(state));
      final reopened = store(const LocalDataIdentity.guest());
      expect(
        (await reopened.exclusive(reopened.read))!.toJson(),
        state.toJson(),
      );
      final account = store(LocalDataIdentity.authenticated('account-a'));
      expect(await account.exclusive(account.read), isNull);
      expect(
        await File('${root.path}/byoc/guest/provisioning.json').exists(),
        isTrue,
      );
    },
  );

  test('account bindings reject a closed partition and log the refusal', () {
    final container = ProviderContainer(
      overrides: [
        localDataIdentityProvider.overrideWith(
          () => _Identity(LocalDataIdentity.authenticated('account-a')),
        ),
        localDataPartitionAccessProvider.overrideWith(
          () => _PartitionAccess(LocalDataPartitionAccess.switching),
        ),
      ],
    );
    addTearDown(container.dispose);
    expect(() => container.read(byocSetupBindingsProvider), throwsA(anything));
    expect(
      logs.any(
        (l) =>
            l.contains('byoc_bindings') &&
            l.contains('errorCode=operation_invalid_state'),
      ),
      isTrue,
    );
    expect(container.read(byocEntryPinsProvider), isNull);
  });

  test(
    'bindings rebuild on account replacement, old store refuses admission',
    () async {
      final a = LocalDataIdentity.authenticated('account-a');
      final b = LocalDataIdentity.authenticated('account-b');
      final origin = Uri.parse('https://mailbox.example');
      Future<String> token() async => 'unused-token-canary';
      final container = ProviderContainer(
        overrides: [
          localDataIdentityProvider.overrideWith(() => _Identity(a)),
          localDataPartitionAccessProvider.overrideWith(
            () => _PartitionAccess(LocalDataPartitionAccess.ready),
          ),
          hermesRelayBaseUriProvider.overrideWithValue(origin),
          byocAccountTokenProvider.overrideWithValue(token),
        ],
      );
      addTearDown(container.dispose);
      final old = container.read(byocSetupBindingsProvider);
      (container.read(localDataIdentityProvider.notifier) as _Identity).replace(
        b,
      );
      final next = container.read(byocSetupBindingsProvider);
      expect(next, isNot(same(old)));
      await expectLater(old.store.exclusive(old.store.read), throwsStateError);
      expect((next.store as AccountProvisioningStore).identity, b);
    },
  );

  test(
    'journal survives restart, separates accounts and fences retired readers',
    () async {
      final root = await Directory('build').createTemp('p9-accounts-');
      addTearDown(() => root.delete(recursive: true));
      var active = true;
      AccountProvisioningStore store(String user) => AccountProvisioningStore(
        identity: LocalDataIdentity.authenticated(user),
        requireCurrent: () {
          if (!active) throw StateError('retired');
        },
        supportDirectory: () async => root,
      );
      final first = store('account-a');
      final state = ProvisioningState(
        plan: ProvisioningPlan(
          operationId: '0123456789abcdef',
          provider: ByocProvider.hetzner,
          location: 'fsn1',
          serverType: 'cx23',
          image: 'ubuntu-24.04',
        ),
      );
      await first.exclusive(() => first.save(state));
      final restarted = store('account-a');
      expect(
        (await restarted.exclusive(restarted.read))!.plan.operationId,
        state.plan.operationId,
      );
      final other = store('account-b');
      expect(await other.exclusive(other.read), isNull);
      final files = await root.list(recursive: true).toList();
      expect(
        files.whereType<File>().where(
          (f) => f.path.endsWith('provisioning.json'),
        ),
        hasLength(1),
      );
      expect(files.any((f) => f.path.contains('account-a')), isFalse);
      active = false;
      await expectLater(first.exclusive(first.read), throwsStateError);
    },
  );

  test(
    'stage and terminal logs contain only enums, codes, counts and durations',
    () async {
      final fixture = SetupFixture();
      final controller = fixture.controller();
      addTearDown(controller.dispose);
      await controller.initialize();
      controller.choose(CloudChoice.hetzner);
      await controller.validateToken('private-token-canary', remember: false);
      await chooseFixtureModel(controller);
      fixture.cloud.boot = () async =>
          throw const ByocException(ByocFailure.unknown, timedOut: true);
      await controller.confirmCreate(confirmed: true);
      expect(
        logs.any(
          (l) =>
              l.contains('byoc_outcome') &&
              l.contains('problem=timed_out') &&
              l.contains('timed_out'),
        ),
        isTrue,
      );
      fixture.cloud.boot = null;
      await controller.resume();
      await controller.cancel(confirmed: true);
      for (final stage in [
        'choose',
        'token',
        'model',
        'plan',
        'create',
        'done',
        'cancelled',
      ]) {
        expect(
          logs.any(
            (l) => l.contains('byoc_stage') && l.contains('state=$stage'),
          ),
          isTrue,
          reason: stage,
        );
      }
      final outcomes = logs.where((l) => l.contains('byoc_outcome')).toList();
      expect(outcomes.any((l) => l.contains('state=done')), isTrue);
      expect(outcomes.any((l) => l.contains('state=cancelled')), isTrue);
      for (final line in logs) {
        expect(line, isNot(contains('private-token-canary')));
        expect(line, isNot(contains(controller.resource!)));
        expect(line, isNot(contains('https://')));
        expect(line, isNot(contains('http://')));
        expect(line, isNot(contains('Falkenstein')));
      }
    },
  );

  test(
    'unread journal preserves the unknown billing outcome and log',
    () async {
      final fixture = SetupFixture();
      final store = AccountProvisioningStore(
        identity: LocalDataIdentity.authenticated('account-a'),
        requireCurrent: () {},
        supportDirectory: () async =>
            throw const FileSystemException('private-path-canary'),
      );
      final controller = ByocSetupController(
        store: store,
        clients: {CloudChoice.hetzner: fixture.cloud},
        tokens: fixture.tokens,
        modelStore: fixture.modelStore,
        credentialsForGateway: (_) => fixture.credentials,
        reachability: fixture.reachability,
        bootstrap: (_, _) async => '#cloud-config',
      );
      addTearDown(controller.dispose);
      await controller.initialize();
      expect(controller.failure, SetupProblem.unknown);
      expect(controller.resourceCreated, isTrue);
      expect(
        logs.any(
          (l) =>
              l.contains('byoc_outcome') &&
              l.contains('state=failed') &&
              l.contains('problem=unknown') &&
              l.contains('resourceCreated=true') &&
              l.contains('errorCode=operation_file_system_failed'),
        ),
        isTrue,
      );
      expect(logs.any((l) => l.contains('private-path-canary')), isFalse);
    },
  );

  test('Hetzner CAX ARM sizes are excluded despite a cheaper quote', () async {
    final fixture = SetupFixture();
    fixture.cloud.images = [
      const CloudImage('ubuntu-24.04', 'Ubuntu 24.04', 'x86'),
      const CloudImage('ubuntu-24.04-arm', 'Ubuntu 24.04', 'arm'),
    ];
    fixture.cloud.catalog = [
      ...(await fixture.cloud.listServerTypes('unused')),
      const CloudServerType(
        id: 'cax11',
        cores: 2,
        memoryGb: 4,
        architecture: 'arm',
        locations: ['fsn1'],
        prices: [CloudPrice(hourly: '0.001', monthly: '1', currency: 'EUR')],
      ),
    ];
    final controller = fixture.controller();
    addTearDown(controller.dispose);
    await controller.initialize();
    controller.choose(CloudChoice.hetzner);
    await controller.validateToken('private-token-canary', remember: false);
    await chooseFixtureModel(controller);
    expect(controller.offers.map((o) => o.size), isNot(contains('cax11')));
    expect(controller.selected!.size, 'compact');
    expect(fixture.cloud.serverCreates, 0);
  });
}

class _PartitionAccess extends LocalDataPartitionAccessNotifier {
  _PartitionAccess(this.access);
  final LocalDataPartitionAccess access;
  @override
  LocalDataPartitionAccess build() => access;
}

class _Identity extends LocalDataIdentityNotifier {
  _Identity(this.identity);
  final LocalDataIdentity identity;
  @override
  LocalDataIdentity build() => identity;
  void replace(LocalDataIdentity next) => state = next;
}
