// SPDX-License-Identifier: MIT
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_runtime.dart';
import 'package:unboundchat/services/hermes/src/hermes_e2e_history_import_coordinator.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../helpers/hermes_runtime_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'session cancellation after construction refuses import with diagnostics',
    () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final repository = DriftHermesMessengerRepository(db);
      var current = true;
      var checks = 0;
      const cancellation = HermesBindingCancelledException('binding_retired');
      void requireCurrent() {
        checks++;
        if (!current) throw cancellation;
      }

      final runtime = HermesE2eRuntime(
        identity: const LocalDataIdentity.guest(),
        repository: repository,
        requireCurrent: requireCurrent,
      );
      addTearDown(() async {
        current = true;
        await runtime.close();
      });
      var gatewayCalls = 0;
      final coordinator = HermesE2eHistoryImportCoordinator(
        repository: repository,
        requireCurrent: requireCurrent,
        gateway: (_) {
          gatewayCalls++;
          throw StateError('cancelled_import_reached_gateway');
        },
      );
      expect(checks, 0);
      expect(gatewayCalls, 0);
      current = false;
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);

      await expectLater(
        coordinator.listHistory('gw-vector'),
        throwsA(same(cancellation)),
      );
      expect(checks, 1);
      expect(gatewayCalls, 0);
      expect(logs.join(), contains('event=api.history_import.started'));
      expect(logs.join(), contains('event=api.history_import.failed'));
      expect(logs.join(), contains('errorRuntimeType=ApplicationError'));
      expect(logs.join(), contains('errorCode=async_read_failed'));
      final coordinatorEvents = logs
          .where((line) => line.contains('event=api.history_import.'))
          .map((line) => line.substring(line.indexOf('event=')))
          .toList();
      logs.clear();
      await expectLater(
        runtime.listHistory('gw-vector'),
        throwsA(same(cancellation)),
      );
      expect(checks, 2);
      expect(
        logs
            .where((line) => line.contains('event=api.history_import.'))
            .map((line) => line.substring(line.indexOf('event=')))
            .toList(),
        coordinatorEvents,
      );
    },
  );

  test('gateway admission is checked after coordinator construction', () async {
    final fixture = await runtimeTestFixture();
    final runtime = fixture.runtime;
    addTearDown(() async {
      await runtime.close();
      await fixture.db.close();
    });
    await runtime.start(runtimeTestRoutes);
    var gatewayCalls = 0;
    var admittedCalls = 0;
    var authorityChecks = 0;
    final admitted = StateError('admitted_gateway_probe');
    final coordinator = HermesE2eHistoryImportCoordinator(
      repository: runtime.repository,
      requireCurrent: () => authorityChecks++,
      gateway: (id) async {
        gatewayCalls++;
        await runtime.gateway(id);
        admittedCalls++;
        // Stop after real admission: no mailbox reply is needed for this probe.
        throw admitted;
      },
    );
    expect(authorityChecks, 0);
    expect(gatewayCalls, 0);
    await expectLater(
      coordinator.listHistory('gw-vector'),
      throwsA(same(admitted)),
    );
    expect(gatewayCalls, 1);
    expect(admittedCalls, 1);
    await runtime.close();
    // close retains the route, so only the closed-owner check can refuse it.
    expect(runtime.ownsGateway('gw-vector'), isTrue);
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    await expectLater(
      coordinator.listHistory('gw-vector'),
      throwsA(
        isA<FormatException>()
            .having((error) => error.runtimeType, 'exact type', FormatException)
            .having((error) => error.message, 'message', 'forbidden'),
      ),
    );
    expect(gatewayCalls, 2);
    expect(admittedCalls, 1);
    expect(authorityChecks, 2);
    final failures = logs.where(
      (line) => line.contains('event=api.history_import.failed'),
    );
    expect(failures, hasLength(1));
    expect(
      failures.single,
      allOf(
        contains('operation=list'),
        contains('reason=invalid_payload'),
        contains('errorRuntimeType=FormatException'),
        contains('errorCode=async_read_failed'),
      ),
    );
  });
}
