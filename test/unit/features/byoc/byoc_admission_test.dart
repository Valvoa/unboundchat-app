// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/byoc/data/byoc_setup_controller.dart';
import 'package:unboundchat/features/byoc/domain/byoc_setup.dart';
import 'package:unboundchat/services/byoc/byoc_models.dart';
import 'package:unboundchat/services/byoc/provisioning_state.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'fixtures.dart';

class _RejectedJournal extends MemoryProgress {
  @override
  Future<void> save(ProvisioningState state) async {
    throw const ByocException(ByocFailure.stateConflict);
  }
}

class _Retirable extends FakeReachability
    implements RetirableConnectorReachability {
  int retirements = 0;
  @override
  void cancelPendingWait() {}
  @override
  Future<void> retire(ProvisioningPlan plan) async {
    retirements++;
  }
}

void main() {
  test(
    'journal admission failure retires unpublished pairing and buys no VM',
    () async {
      final cloud = FakeCloud(), pairing = _Retirable();
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final controller = ByocSetupController(
        store: _RejectedJournal(),
        clients: {CloudChoice.hetzner: cloud},
        tokens: MemoryTokens(),
        reachability: pairing,
        bootstrap: (_, _) async => '#cloud-config',
      );
      addTearDown(controller.dispose);
      await controller.initialize();
      controller.choose(CloudChoice.hetzner);
      await controller.validateToken('fake-provider-token', remember: false);
      await chooseFixtureModel(controller);
      await controller.confirmCreate(confirmed: true);
      expect(cloud.serverCreates, 0);
      expect(pairing.retirements, 1);
      expect(controller.failure, SetupProblem.conflict);
      expect(
        lines.any(
          (line) =>
              line.contains('byoc_plan') &&
              line.contains('byoc_state_conflict'),
        ),
        isTrue,
      );
    },
  );
}
