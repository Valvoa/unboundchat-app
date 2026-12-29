// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/services/byoc/boot_pairing_coordinator.dart';
import 'package:unboundchat/services/byoc/byoc_models.dart';
import 'package:unboundchat/services/byoc/provisioning_orchestrator.dart';
import 'package:unboundchat/services/byoc/provisioning_state.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../features/byoc/fixtures.dart';

class _Owner extends Mock implements ByocBootPairingOwner {}

void main() {
  testWidgets('boot wait can finish after a 25-minute installation', (
    tester,
  ) async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final owner = _Owner();
    when(() => owner.pending()).thenAnswer(
      (_) async => {
        'state': 'pending',
        'setup': {
          'url': 'wss://mailbox.example/e2e/v1',
          'binding': 'gw-window',
        },
      },
    );
    when(() => owner.serverChallenge('42')).thenAnswer((_) async => {});
    when(() => owner.pollProof()).thenAnswer((_) async => {});
    when(() => owner.finish({})).thenAnswer((_) async {});
    var polls = 0, paired = false, settled = false;
    Object? failure;
    final coordinator = BootPairingCoordinator(
      ownerForPlan: (_) => owner,
      mailbox: (_, _, operation, _) async => operation == 'poll'
          ? (++polls == 1
                ? {'candidates': []}
                : {'receipt': <String, dynamic>{}})
          : {},
      onPaired: (_, _) async => paired = true,
      pollInterval: const Duration(minutes: 25),
    );
    final plan = ProvisioningPlan(
      operationId: 'ab' * 16,
      provider: ByocProvider.hetzner,
      location: 'fsn1',
      serverType: 'cx23',
      image: 'ubuntu-24.04',
    );
    final store = MemoryProgress()
      ..state = ProvisioningState(
        plan: plan,
        phase: ProvisioningPhase.waitingConnector,
        serverId: '42',
        firewallId: '7',
      );
    final runner = ProvisioningOrchestrator(
      client: FakeCloud(),
      store: store,
      reachability: coordinator,
    );
    unawaited(
      runner
          .resume(token: 'private-test-token')
          .then<void>(
            (_) => settled = true,
            onError: (Object error) {
              failure = error;
              settled = true;
            },
          ),
    );
    await tester.pump();
    expect(polls, 1);
    await tester.pump(const Duration(minutes: 25));
    expect(failure, isNull);
    expect(settled, isTrue);
    expect(paired, isTrue);
    expect(store.state!.phase, ProvisioningPhase.done);
    expect(
      logs.any(
        (line) => line.contains('boot_wait') && line.contains('state=ok'),
      ),
      isTrue,
    );
    expect(logs.join(), isNot(contains('private-test-token')));
  });
}
