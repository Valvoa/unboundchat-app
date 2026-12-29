// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_run_usage.dart';
import 'package:unboundchat/features/settings/data/providers/budget_provider.dart'
    show BudgetExceededException;
import 'package:unboundchat/services/agent/agent_orchestrator_service.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/cost/cost_reservation_ledger.dart'
    show GenerationAdmissionReservation;

import '../../../helpers/test_database.dart';
import '../../../helpers/test_models.dart';

class _Fixture {
  _Fixture({required this.unpriced, required this.waitTimeout}) {
    service = AgentOrchestratorService(
      runRepository: runs,
      costRecorder:
          ({
            required runId,
            required model,
            required generationId,
            usage,
          }) async {
            settlementStarted.complete();
            await releaseSettlement.future;
            return const AgentRunCostRecordResult(cost: 0.002);
          },
      unpricedCostReader: (model, usage) => unpriced,
      costSettlementWaitTimeout: waitTimeout,
      onCostSettlementWait: (_) => waitStarted.complete(),
    );
  }

  final bool unpriced;
  final Duration waitTimeout;
  final db = createTestDatabase();
  late final runs = AgentRunRepository(db);
  final settlementStarted = Completer<void>();
  final releaseSettlement = Completer<void>();
  final waitStarted = Completer<void>();
  late final AgentOrchestratorService service;
  late final AgentRunCancellationToken token;
  late final int runId;

  Future<void> recordFirstTurn() async {
    final run = await runs.createRun(
      query: 'Use one tool',
      title: 'Cost settlement',
      runType: 'agent_v2',
    );
    runId = run.id;
    token = AgentRunCancellationToken(
      runId: run.id,
      syncId: run.syncId!,
      initialMaxToolIterations: 10,
    );
    await service.runtimeV2RecordUsage(
      runId: run.id,
      model: testModelGpt4o,
      generationId: 'gen-first',
      token: token,
    );
    await settlementStarted.future;
  }

  Future<void> nextPaidTurn() async {
    await service.runtimeV2AdmitPaidCall(model: testModelGpt4o, token: token);
  }

  Future<AgentRunUsage> usage() async => AgentRunUsage.fromMetadata(
    runs.decodeMetadata((await runs.getRun(runId)).metadata),
  );

  Future<void> close() async {
    if (!releaseSettlement.isCompleted) releaseSettlement.complete();
    await runs
        .watchRunBySyncId(token.syncId)
        .firstWhere((run) {
          if (run == null) return false;
          return !AgentRunUsage.fromMetadata(
            runs.decodeMetadata(run.metadata),
          ).isCostPending;
        })
        .timeout(const Duration(seconds: 5));
    await token.dispose();
    await db.close();
  }
}

void main() {
  test(
    'an unpriced turn waits for its own bill before the next turn',
    () async {
      final fixture = _Fixture(
        unpriced: true,
        waitTimeout: const Duration(seconds: 8),
      );
      await fixture.recordFirstTurn();
      addTearDown(fixture.close);

      var admitted = false;
      final next = fixture.nextPaidTurn().then((_) => admitted = true);
      await fixture.waitStarted.future.timeout(const Duration(seconds: 2));
      expect(admitted, isFalse);
      expect((await fixture.usage()).isCostPending, isTrue);

      fixture.releaseSettlement.complete();
      await next;
      expect(admitted, isTrue);
      expect((await fixture.usage()).isCostPending, isFalse);
    },
  );

  test('an unpriced turn times out as cost pending', () async {
    final fixture = _Fixture(unpriced: true, waitTimeout: Duration.zero);
    await fixture.recordFirstTurn();
    addTearDown(fixture.close);

    await expectLater(fixture.nextPaidTurn(), throwsA(isA<Exception>()));
    expect(fixture.waitStarted.isCompleted, isTrue);
    expect((await fixture.usage()).isCostPending, isTrue);
  });

  test(
    'a closing call waits a bounded time and never fails on the bill',
    () async {
      final fixture = _Fixture(
        unpriced: true,
        waitTimeout: const Duration(seconds: 8),
      );
      await fixture.recordFirstTurn();
      addTearDown(fixture.close);

      final closing = ClosingAdmission(
        settlementWait: const Duration(milliseconds: 50),
        atTimeLimit: true,
      );
      final elapsed = Stopwatch()..start();
      await fixture.service.runtimeV2AdmitPaidCall(
        model: testModelGpt4o,
        token: fixture.token,
        closing: closing,
      );
      expect(elapsed.elapsed, lessThan(const Duration(seconds: 1)));
      expect(fixture.waitStarted.isCompleted, isTrue);
      expect(closing.settlement, 'timedOut');
      expect((await fixture.usage()).isCostPending, isTrue);
    },
  );

  test('a closing call refused by the budget still fails', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final runs = AgentRunRepository(db);
    final run = await runs.createRun(
      query: 'Closing',
      title: 'Refused',
      runType: 'agent_v2',
    );
    final token = AgentRunCancellationToken(
      runId: run.id,
      syncId: run.syncId!,
      localDataIdentity: db.localDataIdentity,
    );
    addTearDown(token.dispose);
    final service = AgentOrchestratorService(
      runRepository: runs,
      budgetAdmissionReader: ({required model, required identity}) async =>
          null,
    );
    await expectLater(
      service.runtimeV2AdmitPaidCall(
        model: testModelGpt4o,
        token: token,
        closing: ClosingAdmission(
          settlementWait: Duration.zero,
          atTimeLimit: true,
        ),
      ),
      throwsA(isA<BudgetExceededException>()),
    );
  });

  group('the closing exemption', () {
    late AgentRunRepository runs;
    late AgentRunCancellationToken token;
    late AgentOrchestratorService service;
    late List<String> exemptRequests;
    late int ordinaryAdmissions;
    var sequence = 0;

    setUp(() async {
      final db = createTestDatabase();
      addTearDown(db.close);
      runs = AgentRunRepository(db);
      final run = await runs.createRun(
        query: 'Closing',
        title: 'Exemption',
        runType: 'agent_v2',
      );
      token = AgentRunCancellationToken(
        runId: run.id,
        syncId: run.syncId!,
        localDataIdentity: db.localDataIdentity,
      );
      addTearDown(token.dispose);
      exemptRequests = [];
      ordinaryAdmissions = 0;
      GenerationAdmissionReservation admit(LocalDataIdentity identity) =>
          GenerationAdmissionReservation(
            identity: identity,
            reservationId: 'admission-${sequence++}',
            release: () {},
          );
      service = AgentOrchestratorService(
        runRepository: runs,
        budgetAdmissionReader: ({required model, required identity}) async {
          ordinaryAdmissions++;
          return admit(identity);
        },
        closingAdmissionReader:
            ({
              required model,
              required identity,
              required exemptOperation,
            }) async {
              exemptRequests.add(exemptOperation);
              return (reservation: admit(identity), exemptHold: true);
            },
      );
    });

    Future<GenerationAdmissionReservation?> admit({bool? atTimeLimit}) =>
        service.runtimeV2AdmitPaidCall(
          model: testModelGpt4o,
          token: token,
          closing: atTimeLimit == null
              ? null
              : ClosingAdmission(
                  settlementWait: Duration.zero,
                  atTimeLimit: atTimeLimit,
                ),
        );

    test('only a closing at the time limit sets the cut hold aside', () async {
      final cut = await admit();
      expect(ordinaryAdmissions, 1);

      // A research synthesis after a step cap or a failure: strict.
      final synthesis = ClosingAdmission(
        settlementWait: Duration.zero,
        atTimeLimit: false,
      );
      await service.runtimeV2AdmitPaidCall(
        model: testModelGpt4o,
        token: token,
        closing: synthesis,
      );
      expect(exemptRequests, isEmpty);
      expect(ordinaryAdmissions, 2);
      expect(synthesis.exemptHold, isFalse);

      final timeLimit = ClosingAdmission(
        settlementWait: Duration.zero,
        atTimeLimit: true,
      );
      await service.runtimeV2AdmitPaidCall(
        model: testModelGpt4o,
        token: token,
        closing: timeLimit,
      );
      expect(exemptRequests, [cut!.reservationId]);
      expect(timeLimit.exemptHold, isTrue);
    });

    test("a run's cut hold is forgotten when its turn ends", () async {
      final completion = Completer<void>();
      service.runtimeV2Register(
        runId: token.runId,
        syncId: token.syncId,
        token: token,
        completion: completion.future,
      );
      await admit();
      completion.complete();
      await Future<void>.delayed(Duration.zero);

      // The same run resumed later: a new turn, a new token.
      final resumed = AgentRunCancellationToken(
        runId: token.runId,
        syncId: token.syncId,
        localDataIdentity: token.localDataIdentity,
      );
      addTearDown(resumed.dispose);
      await service.runtimeV2AdmitPaidCall(
        model: testModelGpt4o,
        token: resumed,
        closing: ClosingAdmission(
          settlementWait: Duration.zero,
          atTimeLimit: true,
        ),
      );
      expect(exemptRequests, isEmpty);
      expect(ordinaryAdmissions, 2);
    });
  });

  test('a priced turn does not wait for settlement', () async {
    final fixture = _Fixture(
      unpriced: false,
      waitTimeout: const Duration(seconds: 8),
    );
    await fixture.recordFirstTurn();
    addTearDown(fixture.close);

    await fixture.nextPaidTurn();
    expect(fixture.waitStarted.isCompleted, isFalse);
    expect(fixture.releaseSettlement.isCompleted, isFalse);
    expect((await fixture.usage()).isCostPending, isTrue);
  });
}
