// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/agent/domain/runtime/runtime_settings.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_batch_planner.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_read_models.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/workspace/data/drift_workspace_file_store.dart';
import 'package:unboundchat/features/workspace/data/legacy_project_mount_backend.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/features/agent/domain/memory_store/memory_store.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/agent/runtime/contracts/run_context_registry.dart';
import 'package:unboundchat/services/agent/runtime/contracts/capability_gateway.dart';
import 'package:unboundchat/services/agent/runtime/contracts/session_store.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/tools/files/file_capabilities.dart';
import 'package:unboundchat/services/agent/runtime/tools/files/file_tool_family.dart';

import '../../../../../helpers/test_database.dart';
import 'package:unboundchat/services/agent/runtime/tools/web/web_extract_executor.dart';
import 'package:unboundchat/services/agent/runtime/tools/web/web_tool_family.dart';
import 'package:unboundchat/services/agent/runtime/tools/tool_schema_catalog_adapter.dart';

class _Model extends Fake implements UnifiedModel {}

class _State implements ToolAdapterState {
  final values = <String, Object?>{};
  @override
  Object? read(String key) => values[key];
  @override
  Future<void> write(String key, Object? value) async => values[key] = value;
}

class _Kernel implements KernelInvoker {
  _Kernel(this.invoke);
  final Future<AgentCapabilityResult> Function(String, Map<String, dynamic>)
  invoke;
  @override
  Future<KernelInvocationResult> call(
    String name,
    Map<String, Object?> args,
  ) async {
    final result = await invoke(name, Map<String, dynamic>.from(args));
    return KernelInvocationResult(
      kernelName: name,
      result: result,
      dispatched: true,
      purity:
          name == 'v2_web_extract_url' ||
              name.endsWith('read_file') ||
              name.endsWith('search_files')
          ? AgentCapabilityPurity.pureRead
          : AgentCapabilityPurity.sideEffecting,
    );
  }

  @override
  AgentPermissionDecision preview(String name, Map<String, Object?> args) =>
      AgentPermissionDecision.allow;
}

// Optional command-driven production tool harness. No model/provider API calls.
// Set UNBOUND_ADAPTIVE_TOOL_DIRECTORY to a private temporary directory and run
// this test. Wait for ready.json; write atomic numbered N.request.json objects
// {"tool":"web_extract","arguments":{"urls":["https://example.com"]}}.
// Read N.response.json before choosing the NEXT command from actual results.
// Tools execute against an isolated real Drift workspace/native temp directory.
// Finish with {"tool":"__finish"}. This harness deliberately does not test
// production permission authorization or the model turn loop.
void main() {
  final protocolPath = Platform.environment['UNBOUND_ADAPTIVE_TOOL_DIRECTORY'];
  test(
    'adaptive tool protocol (explicitly enabled)',
    () async {
      final protocol = Directory(protocolPath!);
      await protocol.create(recursive: true);
      final root = await Directory.systemTemp.createTemp(
        'unbound-adaptive-tools-',
      );
      final db = createTestDatabase();
      addTearDown(() async {
        await db.close();
        await root.delete(recursive: true);
      });
      await db.customStatement(
        "INSERT INTO conversations (title) VALUES ('isolated adaptive research')",
      );
      await db.customStatement(
        "INSERT INTO agent_runs (conversation_id,title,query,status) VALUES (1,'adaptive','research','running')",
      );
      final run = await db.select(db.agentRuns).getSingle();
      final runs = AgentRunRepository(db);
      final store = DriftWorkspaceFileStore(
        db,
        WorkspaceStoragePaths(root),
        legacyProjects: LegacyProjectMountBackend(ProjectRepository(db)),
      );
      final contexts = InMemoryRuntimeRunContextRegistry();
      final ledger = SkillReadLedger();
      final now = DateTime.now();
      final turn = RuntimeTurnScope(
        run: run,
        session: AgentSessionRecord(
          id: 1,
          sessionUuid: 'adaptive',
          kind: AgentSessionKind.chat,
          compressionCount: 0,
          counters: const SessionNudgeCounters(),
          todos: const [],
          state: const {},
          createdAt: now,
          updatedAt: now,
        ),
        kind: TurnKind.live,
        model: _Model(),
        workspace: const WorkspaceScopeBinding(conversationId: 1),
        token: AgentRunCancellationToken(runId: run.id, syncId: 'adaptive'),
        surface: ToolSurface.empty,
        skillLedger: ledger,
        skillViews: SkillReadSession(ledger),
        memoryApplier: MemoryBatchApplier(),
        trustedUrlFetchHosts: const {},
        attended: true,
        skillActor: SkillActor.foregroundAgent,
        userRequestedSkillEdit: false,
        privateChat: false,
        projectId: null,
        settings: const AgentRuntimeSettings(),
      );
      contexts.bind(run.id, turn);
      final web = RuntimeWebExtractExecutor(
        contexts: contexts,
        files: () => store,
      );
      final kernel = _Kernel(
        (name, args) => name == 'v2_web_extract_url'
            ? web.execute(
                AgentCapabilityCall(
                  run: run,
                  name: name,
                  arguments: args,
                  executionScope: null,
                ),
              )
            : WorkspaceFileCapability(
                name: name,
                store: store,
                contexts: contexts,
                runs: runs,
              ).execute(
                AgentCapabilityCall(
                  run: run,
                  name: name,
                  arguments: args,
                  executionScope: null,
                ),
              ),
      );
      final adapters = <String, ToolAdapter>{
        ...FileToolFamily().adapters,
        ...const WebRuntimeToolFamily().adapters,
      };
      Future<void> publish(String name, Map<String, Object?> data) async {
        final temporary = File('${protocol.path}/$name.tmp');
        await temporary.writeAsString(jsonEncode(data), flush: true);
        await temporary.rename('${protocol.path}/$name');
      }

      await publish('ready.json', {
        'tools': [
          for (final name in adapters.keys)
            name == 'file_manage'
                ? fileManageSchema
                : const HermesToolSchemaCatalog().functionSchema(name),
        ],
        'provider_calls': false,
        'permission_boundary':
            'isolated harness bypass; not permission verification',
      });
      final state = _State();
      final deadline = DateTime.now().add(const Duration(minutes: 5));
      for (var index = 1; index <= 100 && DateTime.now().isBefore(deadline);) {
        final request = File('${protocol.path}/$index.request.json');
        if (!await request.exists()) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
          continue;
        }
        final command = jsonDecode(await request.readAsString()) as Map;
        final name = command['tool'] as String;
        if (name == '__finish') {
          await publish('$index.response.json', {'finished': true});
          return;
        }
        final adapter = adapters[name];
        if (adapter == null) {
          await publish('$index.response.json', {
            'error': 'Tool unavailable in isolated harness',
            'tool': name,
          });
        } else {
          final args = Map<String, Object?>.from(command['arguments'] as Map);
          final outcome = await adapter.execute(
            ToolInvocationContext(
              toolCallId: 'adaptive-$index',
              toolName: name,
              arguments: args,
              rawArguments: jsonEncode(args),
              turn: turn,
              kernel: kernel,
              state: state,
            ),
          );
          await publish('$index.response.json', {
            'tool': name,
            'outcome': outcome.outcome.name,
            'effect': outcome.effect.name,
            'content': outcome.content,
          });
        }
        index++;
      }
      fail(
        'Adaptive harness reached bounded deadline/command cap without explicit finish.',
      );
    },
    skip: protocolPath == null
        ? 'Set UNBOUND_ADAPTIVE_TOOL_DIRECTORY to drive real sequential tools'
        : false,
    timeout: const Timeout(Duration(minutes: 6)),
  );
}
