// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/byoc/byoc_models.dart';
import 'package:unboundchat/services/byoc/file_provisioning_store.dart';
import 'package:unboundchat/services/byoc/provisioning_orchestrator.dart';
import 'package:unboundchat/services/byoc/provisioning_state.dart';

import '../../features/byoc/fixtures.dart';

ProvisioningPlan plan(String id) => ProvisioningPlan(
  operationId: id,
  provider: ByocProvider.hetzner,
  location: 'fsn1',
  serverType: 'cx23',
  image: 'ubuntu-24.04',
);

void main() {
  for (final phase in ProvisioningPhase.values) {
    test(
      'F3 disk checkpoint $phase admits a new plan only after confirmed delete',
      () async {
        final dir = await Directory('build').createTemp('delete-lifecycle-');
        addTearDown(() => dir.delete(recursive: true));
        final file = File('${dir.path}/journal.json');
        final original = plan('0123456789abcdef');
        final store = FileProvisioningStore(file);
        final state = ProvisioningState(
          plan: original,
          phase: phase,
          serverId: phase == ProvisioningPhase.planned ? null : '42',
          firewallId: phase == ProvisioningPhase.planned ? null : '7',
        );
        await store.exclusive(() => store.save(state));
        // Reopen the actual disk journal, as after process death.
        final reopened = FileProvisioningStore(file);
        final runner = ProvisioningOrchestrator(
          client: FakeCloud(),
          store: reopened,
          reachability: FakeReachability(),
        );
        final next = plan('fedcba9876543210');
        if (phase == ProvisioningPhase.cancelled) {
          // The tombstone still refuses replay of the paid operation it retired.
          await expectLater(
            runner.plan(original),
            throwsA(isA<ByocException>()),
          );
          await runner.plan(next);
        } else {
          await expectLater(runner.plan(next), throwsA(isA<ByocException>()));
        }
        final observed = await reopened.exclusive(reopened.read);
        expect(
          observed!.plan.operationId,
          phase == ProvisioningPhase.cancelled
              ? next.operationId
              : original.operationId,
        );
      },
    );
  }
}
