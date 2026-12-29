// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:unboundchat/features/e2e/presentation/pairing_page.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/byoc/data/agent_setup_policy.dart';
import 'package:unboundchat/features/byoc/data/byoc_setup_controller.dart';
import 'package:unboundchat/features/byoc/domain/byoc_setup.dart';
import 'package:unboundchat/features/byoc/presentation/byoc_setup_screen.dart';
import 'package:unboundchat/features/hermes/presentation/widgets/hermes_command_block.dart';
import 'package:unboundchat/services/byoc/byoc_models.dart';
import 'package:unboundchat/services/byoc/provisioning_state.dart';

import '../../helpers/test_app.dart';
import '../../unit/features/byoc/fixtures.dart';

void main() {
  Future<void> pump(
    WidgetTester tester,
    ByocSetupController controller,
    ByocSetupEntry entry,
  ) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: [agentSetupOfferedProvider.overrideWithValue(true)],
        child: ByocSetupScreen(
          controller: controller,
          entry: entry,
          onConversations: () {},
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets(
    'I have a server opens pairing directly and Back returns to chooser',
    (tester) async {
      final controller = SetupFixture().controller();
      addTearDown(controller.dispose);
      await pump(tester, controller, ByocSetupEntry.any);
      await tester.tap(find.byKey(const ValueKey('byoc-choose-existing')));
      await tester.pumpAndSettle();
      expect(find.byType(E2ePairingPage), findsOneWidget);
      expect(controller.stage, SetupStage.choose);
      Navigator.of(tester.element(find.byType(E2ePairingPage))).pop();
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('byoc-choose-hetzner')), findsOneWidget);
    },
  );

  testWidgets('cloud entry after existing-server visit returns to choose', (
    tester,
  ) async {
    final controller = SetupFixture().controller();
    addTearDown(controller.dispose);
    await controller.initialize();
    await pump(tester, controller, ByocSetupEntry.cloud);
    expect(find.byKey(const ValueKey('byoc-choose-hetzner')), findsOneWidget);
    expect(controller.stage, SetupStage.choose);
  });

  for (final stage in [SetupStage.choose]) {
    testWidgets('any entry retains normal $stage behavior', (tester) async {
      final controller = SetupFixture().controller();
      addTearDown(controller.dispose);
      await controller.initialize();
      await pump(tester, controller, ByocSetupEntry.any);
      expect(controller.stage, stage);
    });
  }

  for (final entry in [ByocSetupEntry.any, ByocSetupEntry.cloud]) {
    testWidgets('$entry cannot override a saved setup', (tester) async {
      final fixture = SetupFixture();
      fixture.store.state = ProvisioningState(
        plan: ProvisioningPlan(
          operationId: '0123456789abcdef',
          provider: ByocProvider.hetzner,
          location: 'fsn1',
          serverType: 'cx23',
          image: 'ubuntu-24.04',
        ),
        phase: ProvisioningPhase.waitingBoot,
        serverId: '42',
        firewallId: '7',
      );
      final controller = fixture.controller();
      addTearDown(controller.dispose);
      await pump(tester, controller, entry);
      expect(controller.hasSavedPlan, isTrue);
      expect(controller.stage, SetupStage.create);
      expect(find.byType(HermesCommandBlock), findsNothing);
      expect(find.byKey(const ValueKey('byoc-choose-hetzner')), findsNothing);
      expect(find.text('42'), findsOneWidget);
    });
  }

  testWidgets('entry preserves an uncommitted token-stage draft', (
    tester,
  ) async {
    final controller = SetupFixture().controller();
    addTearDown(controller.dispose);
    await controller.initialize();
    controller.choose(CloudChoice.hetzner);
    await pump(tester, controller, ByocSetupEntry.any);
    expect(controller.stage, SetupStage.token);
  });
}
