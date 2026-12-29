// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:mocktail/mocktail.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_memory_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_workspace_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/services/agent/agent_capability_kernel.dart';
import 'package:unboundchat/services/agent/agent_orchestrator_service.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';
import 'package:unboundchat/services/cost/cost_reservation_ledger.dart';

class _Paths extends Fake
    with MockPlatformInterfaceMixin
    implements PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String> getApplicationDocumentsPath() async => root;
  @override
  Future<String> getApplicationSupportPath() async => root;
}

/// This executor deliberately ignores cancellation, but retains only A's graph.
class _StubbornWriter implements AgentCapabilityExecutor {
  _StubbornWriter(this.runs, this.memories, this.workspace);
  final AgentRunRepository runs;
  final AgentMemoryRepository memories;
  final AgentWorkspaceRepository workspace;
  final entered = Completer<void>();
  final release = Completer<void>();
  final outcomes = <String, Object?>{};
  @override
  final definition = const AgentCapabilityDefinition(
    name: 'agent_test_stubborn',
    description: 'Test',
    parameters: {'type': 'object', 'properties': {}},
    requiredPermissionCategory: AgentPermissionCategory.workspaceMetadataList,
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.cheap,
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    entered.complete();
    await release.future;
    // Each call goes through the same captured repository used by production
    // capabilities. A closed-handle failure is expected; a B write is not.
    for (final operation in <String, Future<Object?> Function()>{
      'artifact': () => workspace.createBinaryArtifact(
        run: call.run,
        fileName: 'late.txt',
        bytes: [65],
        mimeType: 'text/plain',
      ),
      'memory': () => memories.upsertUserProfileMemory(
        summary: 'Test',
        sourceAgentRunId: call.run.id,
      ),
      'run': () async {
        await runs.updateRun(id: call.run.id, resultMarkdown: 'Test');
        return null;
      },
    }.entries) {
      try {
        await operation.value();
        outcomes[operation.key] = null;
      } catch (error) {
        outcomes[operation.key] = error;
      }
    }
    return AgentCapabilityResult.ok({'done': true});
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() {
    registerFallbackValue(<ChatMessage>[]);
    registerFallbackValue(<Map<String, dynamic>>[]);
  });

  test('fence closes before identity publication and never revives', () async {
    final a = LocalDataIdentity.authenticated('a');
    final b = LocalDataIdentity.authenticated('b');
    var current = a;
    var ready = true;
    var mounted = true;
    final fence = AgentAccountWriteFence(
      isMounted: () => mounted,
      isReady: () => ready,
      activeIdentity: () => current,
    );
    var released = false;
    final reservation = GenerationAdmissionReservation(
      identity: a,
      reservationId: 'test',
      release: () => released = true,
    );
    final token = AgentRunCancellationToken(
      runId: 1,
      syncId: 'run',
      localDataIdentity: a,
      accountWriteAllowed: (identity) => fence.allows(identity!),
      budgetAdmissionReservation: reservation,
    );
    expect(token.accountWritesAllowed, isTrue);
    ready = false;
    expect(token.accountWritesAllowed, isFalse);
    expect(token.throwIfCancelled, throwsA(isA<AgentRunCancelledException>()));
    current = b;
    ready = true;
    expect(token.accountWritesAllowed, isFalse);
    current = a;
    expect(token.accountWritesAllowed, isFalse);
    mounted = false;
    await token.dispose();
    expect(released, isFalse);
    expect(reservation.isActive, isTrue);
  });

  test('uncooperative capability cannot write after A is reopened', () async {
    final root = Directory('build').createTempSync('account-writes-');
    final oldPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(root.absolute.path);
    AppDirectories.clearCache();
    final a = LocalDataIdentity.authenticated('a');
    final b = LocalDataIdentity.authenticated('b');
    var current = a;
    var ready = true;
    final fence = AgentAccountWriteFence(
      isMounted: () => true,
      isReady: () => ready,
      activeIdentity: () => current,
    );
    final dbA = AppDatabase.forTesting(
      NativeDatabase(File('${root.path}/a.sqlite')),
      localDataIdentity: a,
    );
    final dbB = AppDatabase.forTesting(
      NativeDatabase.memory(),
      localDataIdentity: b,
    );
    var closed = false;
    final runs = AgentRunRepository(dbA);
    final registry = AgentRunLifecycleRegistry();
    final container = ProviderContainer(
      overrides: [databaseProvider.overrideWithValue(dbA)],
    );
    container.read(localDataIdentityProvider.notifier).setForTesting(a);
    final workspace = container.read(agentWorkspaceRepositoryProvider);
    AppDatabase? reopenedA;
    final executor = _StubbornWriter(
      runs,
      AgentMemoryRepository(dbA),
      workspace,
    );
    final kernel = AgentCapabilityKernel(
      [executor],
      runRepository: runs,
      permissionService: AgentPermissionService(runs),
    );
    final service = AgentOrchestratorService(
      runRepository: runs,
      lifecycleRegistry: registry,
      cancelAllRunsTimeout: const Duration(milliseconds: 5),
      accountWriteAllowed: (identity) => fence.allows(identity ?? a),
    );
    final barrier = LocalDataWorkAdmissionBarrier(a);
    addTearDown(() async {
      container.dispose();
      await reopenedA?.close();
      if (!closed) await dbA.close();
      await dbB.close();
      AppDirectories.clearCache();
      PathProviderPlatform.instance = oldPaths;
      root.deleteSync(recursive: true);
    });
    const model = UnifiedModel(
      id: 'test',
      name: 'Test',
      provider: ApiProviderType.openRouter,
      supportsTools: true,
    );
    final run = await runs.createRun(
      query: 'Test',
      title: 'Test',
      runType: 'agent_v2',
    );
    await runs.updateRun(id: run.id, status: AgentRunStatus.running);
    final token = AgentRunCancellationToken(
      runId: run.id,
      syncId: run.syncId!,
      localDataIdentity: a,
      accountWriteAllowed: (identity) => fence.allows(identity ?? a),
    );
    final execution = service.runtimeV2Invoke(
      run: run,
      model: model,
      kernel: kernel,
      scope: AgentCapabilityExecutionScope(
        runtimeTier: AgentCapabilityTier.agent,
        advertisedCapabilityNames: {executor.definition.name},
      ),
      kernelToolCall: {
        'id': 'call',
        'type': 'function',
        'function': {'name': executor.definition.name, 'arguments': '{}'},
      },
      token: token,
      trustedUrlFetchHosts: const {},
      pauseContinuation: () => {'version': 2},
    );
    final completion = execution.then<void>((_) {}, onError: (Object _) {});
    service.runtimeV2Register(
      runId: run.id,
      syncId: run.syncId!,
      token: token,
      completion: completion,
    );
    await executor.entered.future.timeout(const Duration(seconds: 5));
    var finished = false;
    final observed = completion.then((_) => finished = true);
    final bRun = await AgentRunRepository(
      dbB,
    ).createRun(query: 'B', title: 'B');
    final bWorkspace = await AgentWorkspaceRepository(
      dbB,
    ).workspaceDirectory(bRun.syncId!);
    final before = (await dbB.customSelect('SELECT * FROM agent_runs').get())
        .map((r) => r.data)
        .toList();
    final aWorkspace = await workspace.workspaceDirectory(run.syncId!);
    expect(aWorkspace.listSync(recursive: true), isEmpty);
    ready = false;
    container
        .read(localDataPartitionAccessProvider.notifier)
        .setAccess(LocalDataPartitionAccess.switching);
    await barrier.closeAndWait();
    await service.cancelAllRunsAndWait().timeout(const Duration(seconds: 1));
    expect(finished, isFalse);
    await dbA.close();
    closed = true;
    current = b;
    ready = true;
    expect(
      () => barrier.acquire(a),
      throwsA(isA<LocalDataWorkAdmissionException>()),
    );
    container.read(localDataIdentityProvider.notifier).setForTesting(b);
    reopenedA = AppDatabase.forTesting(
      NativeDatabase(File('${root.path}/a.sqlite')),
      localDataIdentity: a,
    );
    // Force the second A handle open before releasing the first A run.
    await reopenedA.select(reopenedA.agentRuns).get();
    container.read(localDataIdentityProvider.notifier).setForTesting(a);
    container
        .read(localDataPartitionAccessProvider.notifier)
        .setAccess(LocalDataPartitionAccess.ready);
    current = a;
    executor.release.complete();
    await observed.timeout(const Duration(seconds: 5));
    expect(executor.outcomes.keys, ['artifact', 'memory', 'run']);
    expect(executor.outcomes.values.every((error) => error != null), isTrue);
    expect(
      (await dbB.customSelect('SELECT * FROM agent_runs').get())
          .map((r) => r.data)
          .toList(),
      before,
    );
    expect(await dbB.select(dbB.agentMemories).get(), isEmpty);
    expect(await dbB.select(dbB.agentWorkspaceFiles).get(), isEmpty);
    expect(await dbB.select(dbB.syncQueue).get(), isEmpty);
    expect(bWorkspace.listSync(recursive: true), isEmpty);
    expect(aWorkspace.listSync(recursive: true), isEmpty);
    expect(
      await reopenedA.select(reopenedA.agentWorkspaceFiles).get(),
      isEmpty,
    );
    expect(await reopenedA.select(reopenedA.agentMemories).get(), isEmpty);
  });
}
