// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/database/database_provider.dart';
import '../../../../core/local_data/identity_pinned_reader.dart';
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../core/local_data/local_data_partition_controller.dart';
import '../../../../features/agent/data/providers/agent_runtime_provider.dart';
import '../../../../features/agent/data/repositories/agent_run_repository.dart';
import '../../../../features/agent/data/repositories/agent_skill_store_repository.dart';
import '../../../../features/agent/data/repositories/agent_workspace_repository.dart';
import '../../../../features/agent/domain/agent_capability.dart';
import '../../../../features/agent/domain/agent_permission.dart';
import '../../../../features/chat/presentation/providers/chat_providers.dart';
import '../../../../features/workspace/domain/workspace_file_store.dart';
import '../../../../features/workspace/data/workspace_providers.dart';
import '../contracts/run_context_registry.dart';
import '../code/code_rpc_bridge.dart';
import '../code/execute_code_tool.dart';
import '../delegation/delegation_tool.dart';
import '../schedule/deferred_cron_capability.dart';
import '../memory/memory_providers.dart';
import '../recall/session_search_service.dart';
import '../recall/session_search_tool.dart';
import '../skills/skill_tools.dart';
import '../../code/agent_code_sandbox.dart';
import 'audio/transcribe_audio_executor.dart';
import 'audio/audio_transcription_service.dart';
import 'core/todo_executor.dart';
import 'device/device_executors.dart';
import 'files/file_capabilities.dart';
import 'files/pdf_read_executor.dart';
import 'media/media_executors.dart';
import 'web/web_executors.dart';

/// One skill snapshot serves prompt indexing and kernel tool calls.
final runtimeV2SkillRepositoryProvider = FutureProvider<DriftSkillRepository>((
  ref,
) async {
  final database = ref.watch(databaseProvider);
  final admission = ref.watch(localDataWorkAdmissionBarrierProvider);
  final generation = admission.captureGeneration(database.localDataIdentity);
  final files = await ref.watch(workspaceFileStoreProvider.future);
  admission.requireGeneration(database.localDataIdentity, generation);
  return DriftSkillRepository(
    database,
    projectFiles: files,
    admission: admission,
  );
});

/// Shared dependencies for later tool-family executors.
class RuntimeV2ExecutorDeps {
  const RuntimeV2ExecutorDeps({
    required this.ref,
    required this.contexts,
    required this.files,
    required this.runs,
    required this.runFiles,
  });
  final Ref ref;
  final RuntimeRunContextRegistry contexts;
  final WorkspaceFileStore Function() files;
  final AgentRunRepository runs;
  final AgentWorkspaceRepository runFiles;
}

/// The kernel composition root calls this once. Later lanes append executors.
List<AgentCapabilityExecutor> buildRuntimeV2Executors(
  Ref ref, {
  IdentityPinnedReader? liveRef,
}) {
  final IdentityPinnedReader reader =
      liveRef ??
      ref.read(
        identityPinnedReaderProvider(ref.watch(localDataIdentityProvider)),
      );
  // Contexts and repositories belong to this kernel, even if it is replaced
  // during a turn. Only deferred service reads use the stable reader.
  final contexts = ref.watch(runtimeRunContextRegistryProvider);
  final runs = ref.watch(agentRunRepositoryProvider);
  final files = ref.read(workspaceFileStoreProvider.future);
  final skills = ref.read(runtimeV2SkillRepositoryProvider.future);
  final sandbox = ref.read(agentCodeSandboxProvider) as AgentCodeRpcSandbox;
  return [
    RuntimeTodoListExecutor(
      ref.watch(databaseProvider),
      ref.watch(runtimeRunContextRegistryProvider),
    ),
    for (final name in const [
      'read_file',
      'write_file',
      'patch',
      'search_files',
      'file_manage',
    ]) ...[
      _DeferredFileCapability(files, contexts, runs, 'v2_$name'),
      _DeferredFileCapability(files, contexts, runs, 'v2_project_$name'),
    ],
    for (final name in const ['v2_pdf_read', 'v2_project_pdf_read'])
      _DeferredPdfCapability(files, contexts, sandbox, name),
    for (final name in const [
      'v2_transcribe_audio',
      'v2_project_transcribe_audio',
    ])
      TranscribeAudioExecutor(
        name: name,
        contexts: contexts,
        files: () => reader.read(workspaceFileStoreProvider).requireValue,
        resolveHelper: (call) => resolveAudioTranscriber(reader, call),
      ),
    ref.watch(runtimeMemoryCapabilityProvider),
    ...buildWebRuntimeV2Executors(_deps(ref, reader)),
    ...buildMediaRuntimeV2Executors(_deps(ref, reader)),
    ...buildDeviceRuntimeV2Executors(_deps(ref, reader)),
    RuntimeSessionSearchCapability(
      DriftSessionSearchService(
        ref.watch(databaseProvider),
        ref.watch(messageRepositoryProvider),
      ),
      ref.watch(runtimeRunContextRegistryProvider),
    ),
    for (final name in const [
      'v2_skills_list',
      'v2_skill_view',
      'v2_skill_manage',
    ])
      _DeferredSkillCapability(skills, contexts, name),
    _DeferredCodeCapability(sandbox, reader, contexts),
    RuntimeDelegateTaskExecutor(
      ref.watch(runtimeRunContextRegistryProvider),
      () => reader.read(runtimeDelegationRunnerProvider.future),
      loadRunnerForTurn: (turn) => runtimeDelegationForTurn(reader, turn),
    ),
    DeferredCronCapability(reader, contexts: contexts),
  ];
}

RuntimeV2ExecutorDeps _deps(Ref ref, IdentityPinnedReader reader) =>
    RuntimeV2ExecutorDeps(
      ref: ref,
      contexts: ref.watch(runtimeRunContextRegistryProvider),
      files: () => reader.read(workspaceFileStoreProvider).requireValue,
      runs: ref.watch(agentRunRepositoryProvider),
      runFiles: ref.watch(agentWorkspaceRepositoryProvider),
    );

/// Awaits this kernel's workspace store, which starts opening with the kernel.
class _DeferredFileCapability implements AgentCapabilityExecutor {
  const _DeferredFileCapability(
    this.files,
    this.contexts,
    this.runs,
    this.name,
  );
  final Future<WorkspaceFileStore> files;
  final RuntimeRunContextRegistry contexts;
  final AgentRunRepository runs;
  final String name;

  @override
  AgentCapabilityDefinition get definition =>
      WorkspaceFileCapability.definitionFor(name);

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    call.throwIfCancelled();
    final store = await files;
    call.throwIfCancelled();
    return WorkspaceFileCapability(
      name: name,
      store: store,
      contexts: contexts,
      runs: runs,
    ).execute(call);
  }
}

class _DeferredSkillCapability implements AgentCapabilityExecutor {
  const _DeferredSkillCapability(this.skills, this.contexts, this.name);
  final Future<DriftSkillRepository> skills;
  final RuntimeRunContextRegistry contexts;
  final String name;

  @override
  AgentCapabilityDefinition get definition => AgentCapabilityDefinition(
    name: name,
    description: 'List, read, or manage agent skills.',
    parameters: const {'type': 'object'},
    requiredPermissionCategory: name == 'v2_skill_manage'
        ? AgentPermissionCategory.memoryWrite
        : AgentPermissionCategory.memoryRead,
    purity: name == 'v2_skill_manage'
        ? AgentCapabilityPurity.sideEffecting
        : AgentCapabilityPurity.pureRead,
    costClass: AgentCapabilityCostClass.cheap,
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async =>
      RuntimeSkillCapability(name, await skills, contexts).execute(call);
}

class _DeferredCodeCapability implements AgentCapabilityExecutor {
  const _DeferredCodeCapability(this.sandbox, this.ref, this.contexts);
  final AgentCodeRpcSandbox sandbox;
  final IdentityPinnedReader ref;
  final RuntimeRunContextRegistry contexts;

  RuntimeExecuteCodeExecutor _executor() => RuntimeExecuteCodeExecutor(
    contexts,
    CodeRpcBridgeImpl(sandbox, ref.read(runtimeToolDispatcherProvider)),
  );

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'v2_execute_code',
    description: 'Run JavaScript with approved tool RPC.',
    parameters: {
      'type': 'object',
      'properties': {
        'code': {'type': 'string', 'maxLength': 40000},
        '_executeCodeCallId': {'type': 'string'},
      },
      'required': ['code'],
    },
    requiredPermissionCategory: AgentPermissionCategory.codeExecution,
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.moderate,
    tier: AgentCapabilityTier.agent,
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) =>
      _executor().execute(call);
}

/// Reuses this kernel's admitted file store and existing offline code sandbox.
class _DeferredPdfCapability implements AgentCapabilityExecutor {
  const _DeferredPdfCapability(
    this.files,
    this.contexts,
    this.sandbox,
    this.name,
  );
  final Future<WorkspaceFileStore> files;
  final RuntimeRunContextRegistry contexts;
  final AgentCodeSandbox sandbox;
  final String name;
  @override
  AgentCapabilityDefinition get definition =>
      RuntimePdfReadExecutor.definitionFor(name);
  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    call.throwIfCancelled();
    final store = await files;
    call.throwIfCancelled();
    call.requireRequestCurrent?.call();
    return RuntimePdfReadExecutor(
      name: name,
      store: store,
      contexts: contexts,
      sandbox: sandbox,
    ).execute(call);
  }
}
