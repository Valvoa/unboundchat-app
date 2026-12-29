// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_run_usage.dart';
import 'package:unboundchat/services/agent/agent_orchestrator_service.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';

import '../../../helpers/test_database.dart';
import '../../../helpers/test_models.dart';

void main() {
  test('same-account v2 cost settles once for one generation', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final runs = AgentRunRepository(db);
    final run = await runs.createRun(
      query: 'Cost fence',
      title: 'Cost fence',
      runType: 'agent_v2',
    );
    final identity = LocalDataIdentity.authenticated('account-a');
    final token = AgentRunCancellationToken(
      runId: run.id,
      syncId: run.syncId!,
      localDataIdentity: identity,
    );
    addTearDown(token.dispose);
    var reconciled = 0;
    final service = AgentOrchestratorService(
      runRepository: runs,
      costReservationWriter:
          ({required model, required generationId, usage, admission}) =>
              identity,
      costReconciler:
          ({
            required identity,
            required generationId,
            required exactCost,
            required isNewCostEvent,
            required provider,
          }) => reconciled++,
      costRecorder:
          ({
            required runId,
            required model,
            required generationId,
            usage,
          }) async => const AgentRunCostRecordResult(cost: 0.25),
      unpricedCostReader: (model, usage) => true,
    );

    await service.runtimeV2RecordUsage(
      runId: run.id,
      model: testModelGpt4o,
      generationId: 'gen-first',
      token: token,
    );
    await service.runtimeV2AdmitPaidCall(model: testModelGpt4o, token: token);
    final usage = AgentRunUsage.fromMetadata(
      runs.decodeMetadata((await runs.getRun(run.id)).metadata),
    );
    expect(usage.isCostPending, isFalse);
    expect(usage.totalCost, 0.25);
    expect(reconciled, 1);
  });

  test('v2 account switch before usage record writes no cost', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final runs = AgentRunRepository(db);
    final run = await runs.createRun(
      query: 'Cost fence',
      title: 'Cost fence',
      runType: 'agent_v2',
    );
    var writable = false;
    final token = AgentRunCancellationToken(
      runId: run.id,
      syncId: run.syncId!,
      localDataIdentity: LocalDataIdentity.authenticated('account-a'),
      accountWriteAllowed: (_) => writable,
    );
    addTearDown(token.dispose);
    var recorderCalls = 0;
    final service = AgentOrchestratorService(
      runRepository: runs,
      accountWriteAllowed: (_) => writable,
      costRecorder:
          ({
            required runId,
            required model,
            required generationId,
            usage,
          }) async {
            recorderCalls++;
            return const AgentRunCostRecordResult(cost: 0.25);
          },
    );

    await service.runtimeV2RecordUsage(
      runId: run.id,
      model: testModelGpt4o,
      generationId: 'gen-first',
      token: token,
    );
    final usage = AgentRunUsage.fromMetadata(
      runs.decodeMetadata((await runs.getRun(run.id)).metadata),
    );
    expect(usage.generationCount, 0);
    expect(usage.totalCost, 0);
    expect(recorderCalls, 0);
    writable = true;
  });

  test('detached v2 cost never reconciles after an account switch', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final runs = AgentRunRepository(db);
    final run = await runs.createRun(
      query: 'Cost fence',
      title: 'Cost fence',
      runType: 'agent_v2',
    );
    var writable = true;
    var reconciled = 0;
    final settlementStarted = Completer<void>();
    final releaseSettlement = Completer<void>();
    addTearDown(() {
      if (!releaseSettlement.isCompleted) releaseSettlement.complete();
    });
    final identity = LocalDataIdentity.authenticated('account-a');
    final token = AgentRunCancellationToken(
      runId: run.id,
      syncId: run.syncId!,
      localDataIdentity: identity,
      accountWriteAllowed: (_) => writable,
    );
    addTearDown(token.dispose);
    final service = AgentOrchestratorService(
      runRepository: runs,
      accountWriteAllowed: (_) => writable,
      costReservationWriter:
          ({required model, required generationId, usage, admission}) =>
              identity,
      costReconciler:
          ({
            required identity,
            required generationId,
            required exactCost,
            required isNewCostEvent,
            required provider,
          }) => reconciled++,
      costRecorder:
          ({
            required runId,
            required model,
            required generationId,
            usage,
          }) async {
            settlementStarted.complete();
            await releaseSettlement.future;
            return const AgentRunCostRecordResult(cost: 0.25);
          },
      unpricedCostReader: (model, usage) => true,
    );

    await service.runtimeV2RecordUsage(
      runId: run.id,
      model: testModelGpt4o,
      generationId: 'gen-first',
      token: token,
    );
    await settlementStarted.future;
    writable = false;
    releaseSettlement.complete();
    await expectLater(
      service.runtimeV2AdmitPaidCall(model: testModelGpt4o, token: token),
      throwsA(isA<Exception>()),
    );

    expect(reconciled, 0);
    final stored = await runs.getRun(run.id);
    final usage = AgentRunUsage.fromMetadata(
      runs.decodeMetadata(stored.metadata),
    );
    expect(usage.isCostPending, isTrue);
    expect(usage.totalCost, 0);
  });
}
