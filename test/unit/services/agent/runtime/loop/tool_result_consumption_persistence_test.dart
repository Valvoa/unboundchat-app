// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart' show AgentRun;
import 'package:unboundchat/core/database/tables.dart' show AgentRunStatus;
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/agent/domain/memory_store/memory_store.dart';
import 'package:unboundchat/features/agent/domain/runtime/runtime_settings.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_batch_planner.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_read_models.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/agent/runtime/contracts/capability_gateway.dart';
import 'package:unboundchat/services/agent/runtime/contracts/prompt_types.dart';
import 'package:unboundchat/services/agent/runtime/contracts/session_store.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/loop/tool_dispatcher.dart';
import 'package:unboundchat/services/agent/runtime/loop/tool_round_executor.dart';
import 'package:unboundchat/services/agent/runtime/loop/tool_guardrails.dart';

import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/services/agent/runtime/contracts/run_context_registry.dart';
import 'package:unboundchat/services/agent/runtime/tools/files/file_capabilities.dart';
import 'package:unboundchat/services/agent/runtime/tools/files/file_tool_family.dart';
import 'package:unboundchat/services/agent/runtime/session/drift_session_store.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_pause_repository.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_client.dart';
import 'package:unboundchat/services/agent/runtime/loop/turn_resume.dart';
import '../../../../../helpers/test_database.dart';
import '../../../../../helpers/fake_workspace_file_store.dart';

// Shared actual workspace-capability scaffolding for discovery consumption tests.
RuntimeCapabilityGateway consumptionTestGateway(
  FakeWorkspaceFileStore files,
  InMemoryRuntimeRunContextRegistry contexts,
  AgentRunRepository runs,
) => _Gateway(files, contexts, runs);

const model = UnifiedModel(
  id: 'test',
  name: 'Test',
  provider: ApiProviderType.openRouter,
  supportsTools: true,
);
void main() {
  for (final scenario in [
    'failed_append',
    'complete',
    'clipped',
    'parallel',
    'malformed_delivery',
    'resume_complete',
    'resume_failed_append',
  ]) {
    final failAppend =
        scenario == 'failed_append' || scenario == 'resume_failed_append';
    final permitsWrite =
        scenario == 'complete' ||
        scenario == 'parallel' ||
        scenario == 'resume_complete';
    test('public durable read receipt: $scenario', () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final files = FakeWorkspaceFileStore();
      final sessions = _Store(const SessionNudgeCounters());
      final family = FileToolFamily();
      final specs = [
        for (final name in ['read_file', 'write_file'])
          RuntimeToolSpec(
            name: name,
            functionSchema: const {},
            binding: KernelAdapterBinding(name),
            familyId: 'files',
            parallelClass: name == 'read_file'
                ? ToolParallelClass.pathScopedReader
                : ToolParallelClass.pathScopedWriter,
            kernelNames: {'v2_$name'},
            effectClass: name == 'read_file'
                ? ToolEffectClass.readOnly
                : ToolEffectClass.localWrite,
            resultSpillChars: null,
          ),
      ];
      final surface = ToolSurface(
        tools: specs,
        serverTools: const [],
        aliases: const {},
      );
      final now = DateTime.utc(2026, 9, 27);
      final run = AgentRun(
        id: 1,
        title: '',
        query: '',
        runType: 'agent_v2',
        status: AgentRunStatus.running,
        createdAt: now,
        updatedAt: now,
        localRevision: 1,
        pendingSync: false,
        isDeleted: false,
        syncId: 'run-1',
      );
      final token = AgentRunCancellationToken(runId: 1, syncId: 'run-1');
      final ledger = SkillReadLedger();
      final scope = RuntimeTurnScope(
        run: run,
        session: sessions.session,
        kind: TurnKind.live,
        model: model,
        workspace: const WorkspaceScopeBinding(conversationId: 1),
        token: token,
        surface: surface,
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

      final contexts = InMemoryRuntimeRunContextRegistry()..bind(run.id, scope);
      final gateway = _Gateway(files, contexts, AgentRunRepository(db));
      final dispatcher = RuntimeToolDispatcherImpl(
        registry: _Registry(family, corrupt: scenario == 'malformed_delivery'),
        gateway: gateway,
        store: sessions,
        files: files,
      );
      const path = '/chat/source.txt';
      final source = scenario == 'clipped'
          ? List.generate(300, (i) => 'row-$i ${'x' * 100}').join('\n')
          : 'synthetic original';
      await files.writeText(
        scope.workspace,
        WorkspacePath.parse(path),
        source,
        actor: WorkspaceActor.user,
      );
      if (scenario == 'parallel') {
        await files.writeText(
          scope.workspace,
          WorkspacePath.parse('/chat/other.txt'),
          'synthetic second',
          actor: WorkspaceActor.user,
        );
      }
      sessions.failToolAppend = failAppend;
      Future<void> executeRead() async {
        if (scenario.startsWith('resume_')) {
          final rows = await sessions.append(1, [
            const SessionMessageDraft(
              role: SessionRole.assistant,
              kind: SessionMessageKind.normal,
              content: [],
              toolCalls: [
                SessionToolCall(
                  id: 'read-1',
                  name: 'read_file',
                  argumentsJson: '{"path":"/chat/source.txt"}',
                ),
              ],
            ),
          ]);
          final pause = AgentPauseRecord(
            runId: run.id,
            accountNamespace: 'guest',
            capability: 'v2_read_file',
            arguments: const {'path': path},
            argumentsDigest: '',
            payloadDigest: '',
            permissionCategory: '',
            permissionScope: null,
            deadline: DateTime.now().add(const Duration(minutes: 1)),
            stepId: 1,
            toolCallId: 'read-1#0',
          );
          final resumed =
              await RuntimeTurnResume(
                store: sessions,
                gateway: gateway,
                dispatcher: dispatcher,
              ).resumeParked(
                scope,
                RuntimeV2ResumeTicket(
                  run: run,
                  pause: pause,
                  continuation: {
                    'sessionUuid': scope.session.sessionUuid,
                    'promptFingerprint': null,
                    'assistantRowId': rows.single.id,
                    'toolCallId': 'read-1',
                    'toolName': 'read_file',
                    'invocationIndex': 0,
                  },
                  token: token,
                  model: model,
                  service: _UnusedModelService(),
                ),
              );
          expect(resumed, true);
        } else {
          await ToolRoundExecutor(
            store: sessions,
            dispatcher: dispatcher,
          ).execute(
            turn: scope,
            rawCalls: [
              const SessionToolCall(
                id: 'read-1',
                name: 'read_file',
                argumentsJson: '{"path":"/chat/source.txt"}',
              ),
              if (scenario == 'parallel')
                const SessionToolCall(
                  id: 'read-other',
                  name: 'read_file',
                  argumentsJson: '{"path":"/chat/other.txt"}',
                ),
            ],
            interimText: '',
            policy: const TurnPolicy(maxIterations: 3),
            guard: ToolCallGuardrailController(hardStopEnabled: false),
            emit: (_) {},
          );
        }
      }

      final execution = executeRead();
      if (failAppend) {
        await expectLater(execution, throwsStateError);
      } else {
        await execution;
      }
      expect(
        sessions.rows.where((row) => row.role == SessionRole.tool).length,
        failAppend
            ? 0
            : scenario == 'parallel'
            ? 2
            : 1,
      );

      final persisted = await sessions.getSession(1);
      final record =
          (persisted!.state['adapter.files.file_reads'] as Map?)?[path];
      // Capture the durable authority independently of the write assertion.
      expect(
        record,
        failAppend || scenario == 'malformed_delivery' ? isNull : isNotNull,
        reason: 'Authority and TOOL must commit together',
      );
      if (record is Map) expect(record['baseline'], permitsWrite);
      if (scenario == 'parallel') {
        expect(
          ((persisted.state['adapter.files.file_reads']
                  as Map)['/chat/other.txt']
              as Map)['baseline'],
          true,
        );
      }
      if (scenario == 'malformed_delivery') {
        final row = sessions.rows.singleWhere(
          (row) => row.role == SessionRole.tool,
        );
        expect(row.display.outcome, SessionToolOutcome.error);
        expect(row.text, contains('file_read_coverage_failed'));
      }
      sessions.failToolAppend = false;
      await sessions.append(1, [
        const SessionMessageDraft(
          role: SessionRole.assistant,
          kind: SessionMessageKind.normal,
          content: [],
          toolCalls: [
            SessionToolCall(
              id: 'write-2',
              name: 'write_file',
              argumentsJson:
                  '{"path":"/chat/source.txt","content":"synthetic replacement"}',
            ),
          ],
        ),
      ]);
      final replacement = await dispatcher.dispatchRaw(
        scope,
        toolCallId: 'write-2',
        toolName: 'write_file',
        arguments: const {'path': path, 'content': 'synthetic replacement'},
      );
      expect(
        (await files.readText(scope.workspace, WorkspacePath.parse(path))).text,
        permitsWrite ? 'synthetic replacement' : source,
        reason: 'Only durable read permits replacement',
      );
      expect(
        replacement.outcome,
        permitsWrite ? SessionToolOutcome.ok : SessionToolOutcome.error,
      );
    });
  }
  test(
    'SQLite append rolls back TOOL and state on oversized state patch',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      await db.customStatement(
        "INSERT INTO conversations (title) VALUES ('synthetic')",
      );
      final store = DriftSessionStore(db);
      final session = await store.createSession(
        kind: AgentSessionKind.chat,
        conversationId: 1,
      );
      const draft = SessionMessageDraft(
        role: SessionRole.tool,
        kind: SessionMessageKind.normal,
        content: [SessionTextPart('synthetic complete read')],
        toolCallId: 'read-1',
        toolName: 'read_file',
      );
      await expectLater(
        store.append(
          session.id,
          [draft],
          statePatch: (_) => AgentSessionStatePatch(
            stateUpdates: {'adapter.files.file_reads': 'x' * 65537},
          ),
        ),
        throwsA(isA<SessionPersistenceException>()),
      );
      expect(await store.activeMessages(session.id), isEmpty);
      expect((await store.getSession(session.id))!.state, isEmpty);
      final rows = await store.append(
        session.id,
        [draft],
        statePatch: (_) => const AgentSessionStatePatch(
          stateUpdates: {
            'adapter.files.file_reads': {
              '/chat/source.txt': {'revision': 1, 'baseline': true},
            },
          },
        ),
      );
      expect(rows.single.seq, 1);
      expect(
        (await store.getSession(session.id))!.state['adapter.files.file_reads'],
        isNotNull,
      );
    },
  );
}

class _Registry extends Fake implements ToolRegistry {
  _Registry(this.family, {this.corrupt = false});
  final bool corrupt;
  final FileToolFamily family;
  @override
  ToolAdapter? adapter(String id) => corrupt && id == 'read_file'
      ? _MalformedDelivery(family.adapters[id]!)
      : family.adapters[id];
}

class _Gateway extends Fake implements RuntimeCapabilityGateway {
  @override
  Future<void> recordSearchSourceUrls(
    RuntimeTurnScope turn,
    Iterable<String> urls,
  ) async {}

  _Gateway(this.files, this.contexts, this.runs);
  final FakeWorkspaceFileStore files;
  final InMemoryRuntimeRunContextRegistry contexts;
  final AgentRunRepository runs;
  @override
  AgentPermissionDecision preview(
    RuntimeTurnScope turn,
    String name,
    Map<String, Object?> args,
  ) => AgentPermissionDecision.allow;
  @override
  Future<KernelInvocationResult> invoke(KernelInvocationRequest request) async {
    final result =
        await WorkspaceFileCapability(
          name: request.kernelName,
          store: files,
          contexts: contexts,
          runs: runs,
        ).execute(
          AgentCapabilityCall(
            run: request.turn.run,
            name: request.kernelName,
            arguments: Map<String, dynamic>.from(request.arguments),
            executionScope: null,
          ),
        );
    return KernelInvocationResult(
      kernelName: request.kernelName,
      result: result,
      purity: request.kernelName.endsWith('read_file')
          ? AgentCapabilityPurity.pureRead
          : AgentCapabilityPurity.sideEffecting,
      dispatched: true,
    );
  }
}

class _Store extends Fake implements SessionStore {
  _Store(SessionNudgeCounters counters) : session = _session(counters);
  AgentSessionRecord session;
  final rows = <SessionMessage>[];
  bool failToolAppend = false;
  void setFrozen(FrozenPrompt prompt) {
    session = AgentSessionRecord(
      id: session.id,
      sessionUuid: session.sessionUuid,
      kind: session.kind,
      conversationId: session.conversationId,
      frozenPrompt: prompt,
      compressionCount: session.compressionCount,
      counters: session.counters,
      todos: session.todos,
      state: session.state,
      activeTurnRunId: session.activeTurnRunId,
      createdAt: session.createdAt,
      updatedAt: session.updatedAt,
    );
  }

  @override
  Future<AgentSessionRecord?> getSession(int id) async => session;
  @override
  Future<List<SessionMessage>> append(
    int id,
    List<SessionMessageDraft> drafts, {
    AgentSessionStatePatch Function(List<SessionMessage>)? statePatch,
  }) async {
    if (failToolAppend && drafts.any((d) => d.role == SessionRole.tool)) {
      throw StateError('disk full');
    }
    final result = <SessionMessage>[];
    for (final draft in drafts) {
      final row = SessionMessage(
        id: rows.length + 1,
        sessionId: id,
        seq: rows.length + 1,
        role: draft.role,
        kind: draft.kind,
        content: draft.content,
        toolCalls: draft.toolCalls,
        toolCallId: draft.toolCallId,
        toolName: draft.toolName,
        reasoningText: draft.reasoningText,
        providerReplay: draft.providerReplay,
        active: true,
        turnRunId: draft.turnRunId,
        chatMessageId: draft.chatMessageId,
        effect: draft.effect,
        display: draft.display,
        createdAt: DateTime.now(),
      );
      rows.add(row);
      result.add(row);
    }
    if (statePatch != null) await patchSession(id, statePatch(result));
    return result;
  }

  @override
  Future<List<SessionMessage>> activeMessages(int id) async => rows;
  @override
  Future<SessionMessage?> lastActive(int id) async =>
      rows.isEmpty ? null : rows.last;
  @override
  Future<void> patchSession(int id, AgentSessionStatePatch patch) async {
    session = AgentSessionRecord(
      id: session.id,
      sessionUuid: session.sessionUuid,
      kind: session.kind,
      conversationId: session.conversationId,
      compressionCount: session.compressionCount,
      counters: patch.counters ?? session.counters,
      todos: session.todos,
      state: {...session.state, ...patch.stateUpdates},
      frozenPrompt: session.frozenPrompt,
      lastModelCallAt: patch.lastModelCallAt ?? session.lastModelCallAt,
      lastPromptTokens: patch.lastPromptTokens ?? session.lastPromptTokens,
      activeTurnRunId: patch.clearActiveTurn
          ? null
          : patch.activeTurnRunId ?? session.activeTurnRunId,
      createdAt: session.createdAt,
      updatedAt: DateTime.now(),
    );
  }

  static AgentSessionRecord _session(SessionNudgeCounters counters) =>
      AgentSessionRecord(
        id: 1,
        sessionUuid: 'session-1',
        kind: AgentSessionKind.chat,
        conversationId: 1,
        compressionCount: 0,
        counters: counters,
        todos: const [],
        state: const {},
        createdAt: DateTime.now(),
        updatedAt: DateTime.now(),
      );
}

// Alters only delivery framing after the real read adapter has produced its
// receipt, to exercise callback preparation failure without a state commit.
class _MalformedDelivery extends Fake implements ToolAdapter {
  _MalformedDelivery(this.inner);
  final ToolAdapter inner;
  @override
  List<PlannedKernelInvocation>? preview(ToolInvocationContext ctx) =>
      inner.preview(ctx);
  @override
  Future<ToolExecutionOutcome> execute(ToolInvocationContext ctx) async {
    final raw = await inner.execute(ctx);
    return ToolExecutionOutcome(
      content: 'malformed delivery',
      outcome: raw.outcome,
      effect: raw.effect,
      onResultConsumed: raw.onResultConsumed,
      onResultPersisted: raw.onResultPersisted,
    );
  }
}

class _UnusedModelService extends Fake implements AgentModelService {}
