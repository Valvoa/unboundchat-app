// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/e2e/data/add_code_provider.dart';
import 'package:unboundchat/core/config/interaction_budgets.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/features/e2e/data/e2e_gateway_providers.dart';

import 'runtime_readiness_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late List<String> logs;
  setUp(() {
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
  });
  tearDown(AppLogger.instance.clearSessionSink);

  test('newly enrolled route opens the retained runtime and probes', () async {
    final probes = <String>[];
    final fixture = await RuntimeReadinessFixture.create(
      reachabilityProbe: (binding) async => probes.add(binding),
    );
    addTearDown(fixture.close);
    await fixture.signInBeforePairing();
    expect(fixture.connections, 0);
    fixture.paired = true;
    fixture.container.invalidate(hermesE2eGatewaysProvider);
    final open = fixture.container.read(addCodeEnrollmentRuntimeProvider);
    expect(await openAddCodeEnrollment(() => open('gw-vector')), isTrue);
    expect(fixture.connections, 1);
    expect(fixture.runtime!.ownsGateway('gw-vector'), isTrue);
    expect(probes, ['gw-vector']);
  });

  test('enrollment opens the member runtime and probes immediately', () async {
    var opened = false;
    final result = openAddCodeEnrollment(() async => opened = true);
    expect(opened, isTrue);
    expect(await result, isTrue);
    expect(logs.join(), contains('operation=open state=started'));
    expect(logs.join(), contains('operation=open state=ok'));
  });

  test('runtime failure is diagnosed independently from enrollment', () async {
    expect(
      await openAddCodeEnrollment(() async {
        throw StateError('private-connect-canary');
      }),
      isFalse,
    );
    expect(
      logs.join(),
      allOf(
        contains('event=api.add_code.degraded'),
        contains('stage=enrolled_runtime'),
        contains('errorRuntimeType=StateError'),
        contains('errorCode='),
        isNot(contains('private-connect-canary')),
      ),
    );
  });

  testWidgets('runtime timeout remains distinct and bounded', (tester) async {
    final opening = Completer<void>();
    final result = openAddCodeEnrollment(() => opening.future);
    await tester.pump(InteractionBudgets.hermesRead);
    expect(await result, isFalse);
    expect(
      logs.join(),
      allOf(
        contains('timedOut=true'),
        contains('stage=enrolled_runtime'),
        contains('errorCode='),
      ),
    );
    opening.complete();
    await tester.pump();
  });
}
