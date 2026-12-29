// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/memory_store/memory_store.dart';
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
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/agent/runtime/contracts/run_context_registry.dart';
import 'package:unboundchat/services/agent/runtime/contracts/session_store.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/tools/files/file_capabilities.dart';

import '../../../../../helpers/test_data_builders.dart';
import '../../../../../helpers/test_database.dart';

class _Model extends Fake implements UnifiedModel {}

void main() {
  test('v2 workspace write saves a binary code output with its MIME', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final conversation = await insertTestConversation(db);
    final runs = AgentRunRepository(db);
    final run = await runs.createRun(
      query: 'Make a chart',
      title: 'Chart',
      runType: 'agent_v2',
      conversationId: conversation.id,
    );
    final root = await Directory('build').createTemp('v2-code-output-');
    addTearDown(() => root.delete(recursive: true));
    final store = DriftWorkspaceFileStore(
      db,
      WorkspaceStoragePaths(root),
      legacyProjects: LegacyProjectMountBackend(ProjectRepository(db)),
    );
    final contexts = InMemoryRuntimeRunContextRegistry();
    final now = DateTime.now();
    final ledger = SkillReadLedger();
    final token = AgentRunCancellationToken(runId: run.id, syncId: run.syncId!);
    addTearDown(token.dispose);
    contexts.bind(
      run.id,
      RuntimeTurnScope(
        run: run,
        session: AgentSessionRecord(
          id: 1,
          sessionUuid: 'session',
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
        workspace: WorkspaceScopeBinding(conversationId: conversation.id),
        token: token,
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
      ),
    );

    final result =
        await WorkspaceFileCapability(
          name: 'v2_write_file',
          store: store,
          contexts: contexts,
          runs: runs,
        ).execute(
          AgentCapabilityCall(
            run: run,
            name: 'v2_write_file',
            arguments: {
              'path': '/chat/chart.bin',
              'content_base64': 'AP8=',
              'mime_type': 'application/octet-stream',
            },
            executionScope: null,
          ),
        );

    expect(result.hasError, isFalse);
    expect(result.data['file_id'], isA<String>());
    final path = WorkspacePath.parse('/chat/chart.bin');
    final scope = WorkspaceScopeBinding(conversationId: conversation.id);
    expect(await store.readBytes(scope, path), [0, 255]);
    expect(
      (await store.stat(scope, path))?.mimeType,
      'application/octet-stream',
    );
  });
}
