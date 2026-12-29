// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/byoc/domain/byoc_setup.dart';
import 'package:unboundchat/features/e2e/data/agent_credentials_provider.dart';
import 'package:unboundchat/services/byoc/digital_ocean_client.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../unit/features/byoc/fixtures.dart';
import '../../unit/services/byoc/provider_fixtures.dart';
import 'byoc_setup_screen_test.dart' show pumpSetup;

void main() {
  testWidgets('F2 delete denial shows permission, identity and Retry', (
    tester,
  ) async {
    final fixture = SetupFixture()
      ..credentialFailure = AgentCredentialsFailure.oauthFailed;
    final controller = fixture.controller();
    addTearDown(controller.dispose);
    await controller.initialize();
    controller.choose(CloudChoice.digitalOcean);
    await controller.validateToken('fixture-token', remember: false);
    await chooseFixtureModel(controller);
    await controller.confirmCreate(confirmed: true);
    final resource = controller.resource!;
    final firewall = controller.firewallId!;
    final cloud = DigitalOceanClient(
      adapter: FixtureAdapter((_) => reply({'id': 'forbidden'}, status: 403)),
    );
    addTearDown(cloud.close);
    controller.clients[CloudChoice.digitalOcean] = cloud;
    await pumpSetup(tester, controller, width: 1440);
    await tester.runAsync(() => controller.cancel(confirmed: true));
    await tester.pumpAndSettle();
    expect(
      find.text('This token needs permission to create and delete servers.'),
      findsOneWidget,
    );
    expect(find.text('Deleting your server…'), findsNothing);
    expect(find.text('Sign-in did not finish. Try again.'), findsNothing);
    expect(find.byKey(const ValueKey('byoc-token')), findsNothing);
    expect(find.byKey(const ValueKey('byoc-retry')), findsOneWidget);
    expect(find.text(resource), findsOneWidget);
    expect(find.text('42'), findsOneWidget);
    expect(find.text(firewall), findsOneWidget);
    expect(find.byKey(const ValueKey('byoc-console')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('F3 reopening a retained deleted controller starts at chooser', (
    tester,
  ) async {
    final fixture = SetupFixture();
    final controller = fixture.controller();
    addTearDown(controller.dispose);
    await controller.initialize();
    controller.choose(CloudChoice.hetzner);
    await controller.validateToken('fixture-token', remember: false);
    await chooseFixtureModel(controller);
    await controller.confirmCreate(confirmed: true);
    await pumpSetup(tester, controller);
    await controller.cancel(confirmed: true);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('byoc-cancelled')), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await pumpSetup(tester, controller);
    expect(find.byKey(const ValueKey('byoc-choose-hetzner')), findsOneWidget);
    expect(find.byKey(const ValueKey('byoc-cancelled')), findsNothing);
    expect(find.text('42'), findsNothing);
  });

  testWidgets('F4 confirmed delete removes the old sign-in callout', (
    tester,
  ) async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final fixture = SetupFixture()
      ..credentialFailure = AgentCredentialsFailure.oauthFailed;
    final controller = fixture.controller();
    addTearDown(controller.dispose);
    await controller.initialize();
    controller.choose(CloudChoice.hetzner);
    await controller.validateToken('fixture-token', remember: false);
    await chooseFixtureModel(controller);
    await controller.confirmCreate(confirmed: true);
    await pumpSetup(tester, controller);
    expect(find.text('Sign-in did not finish. Try again.'), findsOneWidget);
    logs.clear();
    await controller.cancel(confirmed: true);
    await tester.pumpAndSettle();
    expect(
      find.text('The server and its firewall have been deleted.'),
      findsOneWidget,
    );
    expect(find.text('Sign-in did not finish. Try again.'), findsNothing);
    expect(
      logs.where((l) => l.contains('operation=byoc_delete ')).last,
      contains('state=ok'),
    );
  });
}
