// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:drift/drift.dart' show Variable;

import 'package:unboundchat/services/agent/code/agent_code_sandbox.dart';
import 'package:unboundchat/services/agent/runtime/code/code_rpc_bridge.dart';
import '../../../../../helpers/runtime_privacy_fixture.dart';
import 'package:unboundchat/services/agent/agent_orchestrator_service.dart';
import 'dart:io';
import 'package:unboundchat/features/agent/domain/agent_chat_settings.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/services/agent/runtime/facade/agent_runtime_facade_impl.dart';
import 'package:unboundchat/services/agent/runtime/facade/turn_bootstrap.dart';
import 'package:unboundchat/services/privacy/ai_transfer_client_admission.dart';
import 'package:unboundchat/services/tools/public_url_fetch_transport.dart';
import 'package:unboundchat/services/agent/runtime/web/web_extractor.dart';
import '../../../../../helpers/research_evaluation/research_evaluation_harness.dart';
import '../../../../../helpers/research_evaluation/evaluation_local_sources.dart';
import '../../../../../helpers/research_evaluation/evaluation_reasoner.dart';
import '../../../../../helpers/research_evaluation/evaluation_task.dart';
import 'package:unboundchat/services/agent/runtime/loop/tool_result_budget.dart';
import 'dart:convert';
import 'package:unboundchat/services/agent/runtime/tools/files/file_tool_family.dart';
import 'package:unboundchat/services/agent/runtime/contracts/run_context_registry.dart';
import 'package:unboundchat/services/agent/runtime/tools/tool_schema_catalog_adapter.dart';
import 'tool_result_consumption_persistence_test.dart'
    show consumptionTestGateway;
import 'package:unboundchat/features/agent/data/repositories/agent_pause_repository.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_client.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/services/agent/runtime/loop/tool_round_executor.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart' show AgentRunStatus;
import 'package:unboundchat/features/agent/domain/memory_store/memory_store.dart';
import 'package:unboundchat/features/agent/domain/runtime/runtime_settings.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_batch_planner.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_read_models.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/agent/runtime/contracts/capability_gateway.dart';
import 'package:unboundchat/services/agent/runtime/contracts/session_store.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/loop/native_discovery_batch_executor.dart';
import 'package:unboundchat/services/agent/runtime/loop/native_discovery_progress.dart';
import 'package:unboundchat/services/agent/runtime/loop/tool_batch_planner.dart';
import 'package:unboundchat/services/agent/runtime/loop/tool_dispatcher.dart';
import 'package:unboundchat/services/agent/runtime/loop/tool_guardrails.dart';
import 'package:unboundchat/services/agent/runtime/loop/turn_resume.dart';
import 'package:unboundchat/services/agent/runtime/session/drift_session_store.dart';
import '../../../../../helpers/test_database.dart';
import '../../../../../helpers/fake_workspace_file_store.dart';
import '../tools/native_tool_catalog_test.dart' show fixture;

part '../../../../../helpers/native_discovery_sqlite_fixture.dart';

void main() {
  test(
    'a native batch can ask for approval after an earlier batch is denied',
    () async {
      final reads = EvaluationLocalReads();
      final target = WorkspacePath.parse('/chat/once.txt');
      final source = WorkspacePath.parse('/chat/source.txt');
      var modelCalls = 0;
      final root = await Directory.systemTemp.createTemp(
        'native-batch-denial-',
      );
      addTearDown(() => root.delete(recursive: true));
      Future<ResearchEvaluationHarness> open(String runId) =>
          ResearchEvaluationHarness.create(
            root: root,
            runId: runId,
            chatSettings: AgentChatSettings(
              autonomy: AgentAutonomyMode.askEveryTime,
            ),
            localReads: reads,
            reasoner: (_) async => _approvalBatchReply(
              ++modelCalls,
              source: source,
              deniedTarget: target,
            ),
          );
      final first = await open('native-batch-before-denial');
      addTearDown(() => first.close(keepRoot: true));
      final chat = await first.createChat();
      final scope = WorkspaceScopeBinding(conversationId: chat);
      await first.files.writeText(
        scope,
        source,
        'Controlled source',
        actor: WorkspaceActor.user,
      );
      final request = RuntimeSendRequest(
        conversationId: chat,
        isNewConversation: false,
        text: 'Run the controlled batch.',
        model: evaluationModel,
        identity: first.db.localDataIdentity,
      );
      const wait = Duration(seconds: 15);
      final firstFacade = _deferredFacade(first);
      final AgentPauseRecord deniedPause;
      final int sessionId;
      final List<Map<String, Object?>> savedRows;
      try {
        expect(
          (await firstFacade.send(request)).status,
          RuntimeSendStatus.started,
        );
        deniedPause = await _actualPause(first, chat).timeout(wait);
        expect(deniedPause.capability, 'v2_write_file');
        sessionId = (await first.sessions.getChatSession(chat))!.id;
        final rows = await first.sessions.messagesForRun(
          sessionId,
          deniedPause.runId,
          includeCopies: true,
        );
        final notices = rows.where(
          (row) => row.display.extra['nativeDiscoveryOuterCallId'] == 'batch-1',
        );
        expect(notices, hasLength(1));
        expect(notices.single.display.hidden, isTrue);
        expect(notices.single.display.outcome, SessionToolOutcome.ok);
        expect(reads.receipts, hasLength(1));
        savedRows = rows.map((row) => row.toJson()).toList();
        // Restore the committed pause without the in-memory permission waiter.
        await first.db.customStatement('VACUUM INTO ?', [
          '${root.path}/parked.sqlite',
        ]);
      } finally {
        await _retireFacade(firstFacade);
      }
      await first.close(keepRoot: true);
      await File(
        '${root.path}/parked.sqlite',
      ).rename('${root.path}/evaluation.sqlite');
      final harness = await open('native-batch-after-denial');
      addTearDown(() => harness.close(keepRoot: true));
      expect(await harness.runs.pauses.get(deniedPause.runId) != null, isTrue);
      await harness.runs.markRunTerminalIfActive(
        id: deniedPause.runId,
        status: AgentRunStatus.cancelled,
        metadataPatch: const {AgentRunLifecycle.statusReason: 'user_denied'},
      );
      expect(await harness.runs.pauses.get(deniedPause.runId), isNull);
      final parked = (await harness.sessions.getSession(sessionId))!;
      expect(parked.activeTurnRunId, deniedPause.runId);
      expect(
        (parked.state[NativeDiscoveryProgress.stateKey] as Map)['turnRunId'],
        deniedPause.runId,
      );
      await _retireFacade(harness.facade);

      final nextFacade = _deferredFacade(harness);
      addTearDown(() => _retireFacade(nextFacade));
      final sent = await nextFacade.send(request);
      expect(sent.status, RuntimeSendStatus.started);
      final next = await harness.db
          .customSelect(
            'SELECT r.id FROM agent_runs r '
            'LEFT JOIN agent_permission_pauses p ON p.run_id = r.id '
            'WHERE r.sync_id = ? AND (p.run_id IS NOT NULL OR r.completed_at IS NOT NULL)',
            variables: [Variable.withString(sent.runSyncId!)],
            readsFrom: {harness.db.agentRuns, harness.db.agentPermissionPauses},
          )
          .watch()
          .firstWhere((rows) => rows.isNotEmpty)
          .timeout(wait);
      final nextRun = await harness.runs.getRun(next.single.read<int>('id'));
      final nextPause = await harness.runs.pauses.get(nextRun.id);
      final nextReason = harness.runs.decodeMetadata(
        nextRun.metadata,
      )[AgentRunLifecycle.statusReason];
      expect(
        nextPause?.capability,
        'v2_write_file',
        reason: 'New run status: ${nextRun.status.name}, reason: $nextReason',
      );
      expect(nextRun.id, isNot(deniedPause.runId));
      final denied = await harness.runs.getRun(deniedPause.runId);
      final metadata = harness.runs.decodeMetadata(denied.metadata);
      expect(denied.status, AgentRunStatus.cancelled);
      expect(metadata[AgentRunLifecycle.statusReason], 'user_denied');
      expect(await harness.runs.pauses.get(denied.id), isNull);
      final permissions = AgentPermissionState.fromRunMetadata(metadata);
      expect(
        permissions.grants,
        agentAutonomyGrants[AgentAutonomyMode.askEveryTime],
      );
      expect(permissions.scopedGrants, isEmpty);
      expect(await harness.files.stat(scope, target) == null, isTrue);
      expect(reads.receipts, hasLength(1));
      final after = await harness.sessions.messagesForRun(
        sessionId,
        denied.id,
        includeCopies: true,
      );
      final earlierRows = after
          .where((row) => row.kind != SessionMessageKind.syntheticToolResult)
          .map((row) => row.toJson())
          .toList();
      expect(earlierRows, hasLength(savedRows.length));
      expect(
        equals(savedRows).matches(earlierRows, {}),
        isTrue,
        reason: 'The saved rows must retain their IDs and contents.',
      );
      final session = (await harness.sessions.getSession(sessionId))!;
      final progress = session.state[NativeDiscoveryProgress.stateKey] as Map;
      expect(progress['turnRunId'], nextRun.id);
    },
  );

  test('harness close joins cancelled and paused SQLite watchers', () async {
    final h = await ResearchEvaluationHarness.create(
      runId: 'stream-close-race',
      reasoner: (_) async => throw StateError('No model call expected'),
    );
    final first = h.db.customSelect('SELECT 1').watch().listen((_) {});
    final received = Completer<void>();
    final second = h.db.customSelect('SELECT 2').watch().listen((_) {
      if (!received.isCompleted) received.complete();
    });
    await received.future;
    second.pause();
    // Drift's last-listener removal timer runs while close waits for the
    // paused stream. Resuming it must still let the original close finish.
    await first.cancel();
    Timer.run(second.resume);
    await h.close();
    expect(h.isRetired, isTrue);
  });

  test('harness close needs no clock tick', () async {
    final h = await ResearchEvaluationHarness.create(
      runId: 'stream-close-frozen-clock',
      reasoner: (_) async => throw StateError('No model call expected'),
    );
    try {
      // Like a widget test, only microtasks can make progress here. A new
      // event-loop delay in close would leave this original future pending.
      await runZoned(
        () async {
          final watcher = h.db.customSelect('SELECT 1').watch().listen((_) {});
          await watcher.cancel();
          await h.close(keepRoot: true);
        },
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, callback) =>
              _FrozenTimer(),
        ),
      );
      expect(h.isRetired, isTrue);
    } finally {
      await h.close(keepRoot: true);
      await h.root.delete(recursive: true);
    }
  });

  for (final boundary in [
    'stop',
    'account',
    'generation',
    'privacy',
    'state-limit',
  ]) {
    test(
      'SQLite batch fences $boundary without replay or a later entry',
      () async {
        final db = createTestDatabase();
        addTearDown(db.close);
        final store = DriftSessionStore(db);
        final runs = AgentRunRepository(db);
        final run = await runs.createRun(
          query: '',
          title: '',
          runType: 'agent_v2',
        );
        var session = await store.createSession(kind: AgentSessionKind.child);
        await store.patchSession(
          session.id,
          AgentSessionStatePatch(activeTurnRunId: run.id),
        );
        final privacy = RuntimePrivacyFixture(
          db.localDataIdentity,
          enabled: true,
        );
        final generation = privacy.barrier.captureGeneration(
          db.localDataIdentity,
        );
        var accountCurrent = true;
        final token = AgentRunCancellationToken(
          runId: run.id,
          syncId: run.syncId!,
          localDataIdentity: db.localDataIdentity,
          admissionBarrier: privacy.barrier,
          privacyPolicy: await privacy.read(db.localDataIdentity),
          accountWriteAllowed: (identity) =>
              accountCurrent &&
              identity == db.localDataIdentity &&
              privacy.barrier.isCurrentGeneration(
                db.localDataIdentity,
                generation,
              ),
        );
        addTearDown(token.dispose);
        const outerSpec = RuntimeToolSpec(
          name: 'tool_call',
          functionSchema: {},
          binding: NativeDiscoveryBinding(),
          parallelClass: ToolParallelClass.barrier,
          effectClass: ToolEffectClass.readOnly,
          kernelNames: {},
          familyId: 'native_discovery',
        );
        final surface = ToolSurface(
          tools: [fixture('write_file'), outerSpec],
          serverTools: [],
          aliases: {},
        );
        final ledger = SkillReadLedger();
        session = (await store.getSession(session.id))!;
        final turn = RuntimeTurnScope(
          run: run,
          session: session,
          kind: TurnKind.live,
          model: const UnifiedModel(
            id: 'test',
            name: 'Test',
            provider: ApiProviderType.openRouter,
          ),
          workspace: const WorkspaceScopeBinding(conversationId: 1),
          token: token,
          surface: surface,
          skillLedger: ledger,
          skillViews: SkillReadSession(ledger),
          memoryApplier: MemoryBatchApplier(),
          trustedUrlFetchHosts: {},
          attended: true,
          skillActor: SkillActor.foregroundAgent,
          userRequestedSkillEdit: false,
          privateChat: false,
          projectId: null,
          settings: const AgentRuntimeSettings(),
        );
        final args = {
          'calls': [
            {
              'name': 'write_file',
              'arguments': {'path': '/chat/first'},
            },
            {
              'name': 'write_file',
              'arguments': {'path': '/chat/second'},
            },
          ],
        };
        final outer = SessionToolCall(
          id: 'guarded-batch',
          name: 'tool_call',
          argumentsJson: jsonEncode(args),
        );
        await store.append(session.id, [
          SessionMessageDraft(
            role: SessionRole.assistant,
            kind: SessionMessageKind.normal,
            content: [],
            toolCalls: [outer],
            turnRunId: run.id,
          ),
        ]);
        if (boundary == 'state-limit') {
          final padding = {'padding': 'x' * (agentSessionStateMaxBytes - 32)};
          expect(
            utf8.encode(jsonEncode(padding)).length,
            lessThanOrEqualTo(agentSessionStateMaxBytes),
          );
          await store.patchSession(
            session.id,
            AgentSessionStatePatch(stateUpdates: padding),
          );
        }
        final dispatcher = RuntimeToolDispatcherImpl(
          registry: _UnusedRegistry(),
          gateway: _UnusedGateway(),
          store: store,
          files: FakeWorkspaceFileStore(),
        );
        var effects = 0;
        final executor = NativeDiscoveryBatchExecutor(
          store: store,
          dispatcher: dispatcher,
          persistOuter: (_, _, _, _) async {},
          executeEntry: (_, _, _, _) async {
            effects++;
            switch (boundary) {
              case 'stop':
                token.cancel();
              case 'account':
                accountCurrent = false;
              case 'generation':
                await privacy.barrier.closeAndWait();
                privacy.barrier.open(db.localDataIdentity);
              case 'privacy':
                await privacy.setEnabled(false);
            }
            return const ToolExecutionOutcome(
              content: 'Controlled effect completed before authority changed.',
              outcome: SessionToolOutcome.ok,
              effect: SessionEffect.executed,
            );
          },
        );
        Future<ToolExecutionOutcome> execute() => executor.execute(
          turn,
          ToolBatchCall(
            spec: outerSpec,
            arguments: args,
            toolCallId: outer.id,
            previewSafe: false,
          ),
          ToolCallGuardrailController(hardStopEnabled: false),
          (_) {},
        );
        await expectLater(
          execute(),
          throwsA(
            boundary == 'state-limit'
                ? isA<ArgumentError>()
                : boundary == 'privacy'
                ? isA<AiTransferAdmissionException>()
                : isA<AgentRunCancelledException>(),
          ),
        );
        expect(effects, boundary == 'state-limit' ? 0 : 1);
        final actual = (await store.getSession(session.id))!;
        if (boundary == 'state-limit') {
          expect(
            actual.state.containsKey(NativeDiscoveryProgress.stateKey),
            false,
          );
        } else {
          final progress = NativeDiscoveryProgress.fromJson(
            (actual.state[NativeDiscoveryProgress.stateKey] as Map)
                .cast<String, Object?>(),
          );
          expect(progress.inFlightEntryIndex, 0);
          expect(progress.nextEntryIndex, 0);
          expect(progress.earlierOutcomeRowIds, isEmpty);
        }
        await expectLater(
          execute(),
          throwsA(
            boundary == 'state-limit' ? isA<ArgumentError>() : isA<Exception>(),
          ),
        );
        expect(effects, boundary == 'state-limit' ? 0 : 1);
        expect(
          (await store.activeMessages(session.id)).where(
            (row) =>
                row.role == SessionRole.tool ||
                row.display.extra.containsKey('nativeDiscoveryOuterCallId'),
          ),
          isEmpty,
        );
      },
    );
  }

  test(
    'public facade native batch resumes real saved permission then pauses again after exactly one write',
    () async {
      final roots = [
        await Directory.systemTemp.createTemp('d79-first-'),
        await Directory.systemTemp.createTemp('d79-restored-'),
      ];
      ResearchEvaluationHarness? first;
      ResearchEvaluationHarness? restored;
      AgentRuntimeFacadeImpl? facade;
      final transport = _LocalDocumentation();
      final seen = <Map<String, Object?>>[];
      Map<String, Object?> finish() => {
        'content': 'Controlled batch complete.',
        'complete': true,
        'tool_calls': [],
        'usage': {
          'input_tokens': 1,
          'output_tokens': 1,
          'cached_input_tokens': 0,
        },
      };
      try {
        first = await ResearchEvaluationHarness.create(
          root: roots[0],
          runId: 'native-batch-before-snapshot',
          chatSettings: AgentChatSettings(
            autonomy: AgentAutonomyMode.askEveryTime,
          ),
          webExtractorFactory: (spill) =>
              WebExtractor(transport: transport, spillWriter: spill),
          // A loaded model may reply after the old five-second polling budget.
          reasoner: (_) => Future.delayed(
            const Duration(milliseconds: 5100),
            () => {
              'content': '',
              'complete': false,
              'tool_calls': [
                {
                  'id': 'real-batch',
                  'name': 'tool_call',
                  'arguments_json': jsonEncode({
                    'calls': [
                      {
                        'name': 'write_file',
                        'arguments': {
                          'path': '/chat/once.txt',
                          'content': 'write exactly once',
                        },
                      },
                      {
                        'name': 'web_extract',
                        'arguments': {
                          'urls': ['https://fixture.example/controlled-doc'],
                        },
                      },
                    ],
                  }),
                },
              ],
              'usage': {
                'input_tokens': 1,
                'output_tokens': 1,
                'cached_input_tokens': 0,
              },
            },
          ),
        );
        facade = _deferredFacade(first);
        final chat = await first.createChat();
        final sent = await facade.send(
          RuntimeSendRequest(
            conversationId: chat,
            isNewConversation: false,
            text:
                'Create the controlled file and read the controlled document.',
            model: EvaluationTask.fromJson({
              'version': 1,
              'id': 'real-native-batch',
              'question': 'Controlled native batch.',
            }).model,
            identity: first.db.localDataIdentity,
          ),
        );
        expect(sent.status, RuntimeSendStatus.started);
        final pause = await _actualPause(first, chat);
        expect(pause.capability, 'v2_write_file');
        expect(transport.requests, 0);
        final pending = (await first.sessions.getChatSession(chat))!;
        expect(pending.frozenPrompt!.surface.version, 2);
        expect(
          (pending.state[NativeDiscoveryProgress.stateKey]
              as Map)['inFlightEntryIndex'],
          0,
        );
        await first.db.customStatement('VACUUM INTO ?', [
          '${roots[1].path}/evaluation.sqlite',
        ]);
        await _retireFacade(facade);
        facade = null;
        await first.close(keepRoot: true);
        expect(first.isRetired, true);
        first = null;
        restored = await ResearchEvaluationHarness.create(
          root: roots[1],
          runId: 'native-batch-after-snapshot',
          chatSettings: AgentChatSettings(
            autonomy: AgentAutonomyMode.askEveryTime,
          ),
          webExtractorFactory: (spill) =>
              WebExtractor(transport: transport, spillWriter: spill),
          reasoner: (request) async {
            seen.add(request);
            return finish();
          },
        );
        restored.orchestrator.runtimeV2ModelResolver = (_) async =>
            _SavedBatchModel(
              runId: 'native-batch-restored-model',
              reasoner: (request) async {
                seen.add(request);
                return finish();
              },
            );
        expect(
          (await restored.runs.pauses.get(pause.runId))!.payloadDigest,
          pause.payloadDigest,
        );
        expect(
          (await restored.permissions.allowOnceForRun(
            runId: pause.runId,
            category: AgentPermissionCategory.workspaceArtifactWrite,
            scope: pause.permissionScope,
          )).applied,
          true,
        );
        await restored.orchestrator.recheckPermissionWaits();
        final second = await _actualPause(
          restored,
          chat,
          otherDigest: pause.payloadDigest,
        );
        expect(second.capability, 'v2_web_extract_url');
        final midway = (await restored.sessions.getChatSession(chat))!;
        final progress = NativeDiscoveryProgress.fromJson(
          (midway.state[NativeDiscoveryProgress.stateKey] as Map)
              .cast<String, Object?>(),
        );
        expect(progress.nextEntryIndex, 1);
        expect(progress.inFlightEntryIndex, 1);
        final written = await restored.files.readText(
          WorkspaceScopeBinding(conversationId: chat),
          WorkspacePath.parse('/chat/once.txt'),
        );
        expect(written.text, 'write exactly once');
        final firstRevision = written.entry.revision;
        expect(transport.requests, 0);
        expect(seen, isEmpty);
        expect(
          (await restored.permissions.allowOnceForRun(
            runId: second.runId,
            category: AgentPermissionCategory.urlFetch,
            scope: second.permissionScope,
          )).applied,
          true,
        );
        await restored.orchestrator.recheckPermissionWaits();
        final terminal = await restored.facade
            .watchTurn(chat)
            .firstWhere(
              (state) => !state.active && state.lastStopReason != null,
            )
            .timeout(const Duration(seconds: 5));
        expect(terminal.lastStopReason, TurnStopReason.completed);
        expect(transport.requests, 1);
        expect(seen, hasLength(1));
        final after = (await restored.sessions.getChatSession(chat))!;
        expect(
          after.state.containsKey(NativeDiscoveryProgress.stateKey),
          false,
        );
        expect(
          (await restored.files.readText(
            WorkspaceScopeBinding(conversationId: chat),
            WorkspacePath.parse('/chat/once.txt'),
          )).entry.revision,
          firstRevision,
        );
        final rows = await restored.sessions.activeMessages(after.id);
        expect(
          rows.where(
            (row) =>
                row.toolCallId == 'real-batch' && row.role == SessionRole.tool,
          ),
          hasLength(1),
        );
        expect(
          rows.where(
            (row) =>
                row.display.extra['nativeDiscoveryOuterCallId'] == 'real-batch',
          ),
          hasLength(2),
        );
        expect(
          rows
              .where(
                (row) =>
                    row.display.extra['nativeDiscoveryOuterCallId'] ==
                    'real-batch',
              )
              .every((row) => !row.isSentToModel),
          true,
        );
      } finally {
        // Failure before the snapshot must retire the extra owner too; the
        // harness only knows how to wait for its own facade.
        if (facade != null) await _retireFacade(facade);
        await first?.close(keepRoot: true);
        await restored?.close(keepRoot: true);
        for (final root in roots) {
          if (await root.exists()) await root.delete(recursive: true);
        }
      }
    },
  );

  for (final fail in [false, true]) {
    test(
      'SQLite journal ${fail ? 'retains uncertain effect without replay' : 'atomically advances hidden outcomes'}',
      () async {
        final db = createTestDatabase();
        addTearDown(db.close);
        final store = _Store(db);
        await AgentRunRepository(
          db,
        ).createRun(query: '', title: '', runType: 'agent_v2');
        var session = await store.createSession(kind: AgentSessionKind.child);
        await store.patchSession(
          session.id,
          const AgentSessionStatePatch(activeTurnRunId: 1),
        );
        session = (await store.getSession(session.id))!;
        final now = DateTime.utc(2026, 10, 4);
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
          syncId: 'run',
        );
        final token = AgentRunCancellationToken(runId: 1, syncId: 'run');
        final entry = fixture('write_file');
        const outerSpec = RuntimeToolSpec(
          name: 'tool_call',
          functionSchema: {},
          binding: NativeDiscoveryBinding(),
          parallelClass: ToolParallelClass.barrier,
          effectClass: ToolEffectClass.readOnly,
          kernelNames: {},
          familyId: 'native_discovery',
        );
        final surface = ToolSurface(
          tools: [entry, outerSpec],
          serverTools: const [],
          aliases: const {},
        );
        final ledger = SkillReadLedger();
        final scope = RuntimeTurnScope(
          run: run,
          session: session,
          kind: TurnKind.live,
          model: const UnifiedModel(
            id: 'test',
            name: 'Test',
            provider: ApiProviderType.openRouter,
          ),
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
        final args = <String, Object?>{
          'calls': [
            {
              'name': 'write_file',
              'arguments': {'path': '/chat/a'},
            },
          ],
        };
        final outer = SessionToolCall(
          id: 'outer',
          name: 'tool_call',
          argumentsJson: jsonEncode(args),
        );
        await store.append(session.id, [
          SessionMessageDraft(
            role: SessionRole.assistant,
            kind: SessionMessageKind.normal,
            content: const [],
            toolCalls: [outer],
            turnRunId: 1,
          ),
        ]);
        final gateway = _UnusedGateway();
        final dispatcher = RuntimeToolDispatcherImpl(
          registry: _UnusedRegistry(),
          gateway: gateway,
          store: store,
          files: FakeWorkspaceFileStore(),
        );
        var effects = 0;
        final executor = NativeDiscoveryBatchExecutor(
          store: store,
          dispatcher: dispatcher,
          executeEntry: (call, turn, guard, emit) async {
            final persisted =
                (await store.getSession(
                      session.id,
                    ))!.state[NativeDiscoveryProgress.stateKey]
                    as Map;
            expect(persisted['inFlightEntryIndex'], 0);
            effects++;
            return const ToolExecutionOutcome(
              content: 'controlled native-effect result',
              outcome: SessionToolOutcome.ok,
              effect: SessionEffect.executed,
            );
          },
          persistOuter: (turn, call, outcome, emit) async {},
        );
        store.failOutcome = fail;
        Future<ToolExecutionOutcome> execute() => executor.execute(
          scope,
          ToolBatchCall(
            spec: outerSpec,
            arguments: args,
            toolCallId: outer.id,
            previewSafe: false,
          ),
          ToolCallGuardrailController(hardStopEnabled: false),
          (_) {},
        );
        if (fail) {
          await expectLater(execute(), throwsStateError);
          expect(effects, 1);
          await expectLater(
            execute(),
            throwsA(isA<SessionPersistenceException>()),
          );
          expect(effects, 1);
          store.failOutcome = false;
          await RuntimeTurnResume(
            store: store,
            dispatcher: dispatcher,
            gateway: gateway,
          ).repairInterrupted(scope);
          final rows = await store.activeMessages(session.id);
          final result = rows.singleWhere((r) => r.role == SessionRole.tool);
          expect(result.toolCallId, 'outer');
          expect(result.effect, SessionEffect.unknown);
          expect(
            (await store.getSession(
              session.id,
            ))!.state.containsKey(NativeDiscoveryProgress.stateKey),
            isFalse,
          );
        } else {
          await execute();
          final reopened = DriftSessionStore(db);
          final progress = NativeDiscoveryProgress.fromJson(
            ((await reopened.getSession(
                      session.id,
                    ))!.state[NativeDiscoveryProgress.stateKey]
                    as Map)
                .cast<String, Object?>(),
          );
          expect(progress.nextEntryIndex, 1);
          expect(progress.inFlightEntryIndex, isNull);
          final row = (await reopened.activeMessages(
            session.id,
          )).singleWhere((r) => r.role == SessionRole.notice);
          expect(progress.earlierOutcomeRowIds, [row.id]);
          expect(row.isSentToModel, isFalse);
          expect(row.display.hidden, isTrue);
          expect(row.effect, SessionEffect.executed);
          expect(effects, 1);
          await store.patchSession(
            session.id,
            const AgentSessionStatePatch(
              stateRemovals: {NativeDiscoveryProgress.stateKey},
            ),
          );
          final round =
              await ToolRoundExecutor(
                store: store,
                dispatcher: dispatcher,
              ).execute(
                turn: scope,
                rawCalls: [
                  SessionToolCall(
                    id: 'round',
                    name: 'tool_call',
                    argumentsJson: jsonEncode(args),
                  ),
                ],
                interimText: '',
                policy: const TurnPolicy(maxIterations: 3),
                guard: ToolCallGuardrailController(hardStopEnabled: false),
                emit: (_) {},
              );
          expect(round.callCount, 1);
          expect(gateway.calls, 1);
          expect(gateway.ids, ['round:native:0']);
          final finalRows = await store.activeMessages(session.id);
          final public = finalRows.singleWhere(
            (r) => r.role == SessionRole.tool,
          );
          expect(public.toolCallId, 'round');
          expect(public.toolName, 'tool_call');
          expect(public.effect, SessionEffect.executed);
          final text = public.content
              .whereType<SessionTextPart>()
              .map((p) => p.text)
              .join();
          expect((jsonDecode(text) as Map)['results'], hasLength(1));
          expect(
            (await store.getSession(
              session.id,
            ))!.state.containsKey(NativeDiscoveryProgress.stateKey),
            isFalse,
          );

          final resumeArgs = <String, Object?>{
            'calls': [
              {
                'name': 'write_file',
                'arguments': {'path': '/chat/first'},
              },
              {
                'name': 'write_file',
                'arguments': {'path': '/chat/second'},
              },
            ],
          };
          final resumeCall = SessionToolCall(
            id: 'resumed',
            name: 'tool_call',
            argumentsJson: jsonEncode(resumeArgs),
          );
          final resumeRows = await store.append(session.id, [
            SessionMessageDraft(
              role: SessionRole.assistant,
              kind: SessionMessageKind.normal,
              content: const [],
              toolCalls: [resumeCall],
              turnRunId: run.id,
            ),
          ]);
          final pausedProgress = NativeDiscoveryProgress(
            sessionUuid: session.sessionUuid,
            turnRunId: run.id,
            assistantRowId: resumeRows.single.id,
            outerToolCallId: resumeCall.id,
            surfaceFingerprint: surface.fingerprint,
            argumentsSha256: NativeDiscoveryProgress.argumentsHash(
              resumeCall.argumentsJson,
            ),
            entryCount: 2,
            nextEntryIndex: 0,
            earlierOutcomeRowIds: const [],
          ).begin();
          await store.patchSession(
            session.id,
            AgentSessionStatePatch(
              stateUpdates: {
                NativeDiscoveryProgress.stateKey: pausedProgress.toJson(),
              },
            ),
          );
          final first = await saveNativeEntryOutcome(
            store: store,
            turn: scope,
            progress: pausedProgress,
            name: 'write_file',
            outcome: const ToolExecutionOutcome(
              content: 'first effect already committed',
              outcome: SessionToolOutcome.ok,
              effect: SessionEffect.executed,
            ),
          );
          final pending = first.begin();
          await store.patchSession(
            session.id,
            AgentSessionStatePatch(
              stateUpdates: {
                NativeDiscoveryProgress.stateKey: pending.toJson(),
              },
            ),
          );
          final continuation = <String, Object?>{
            'sessionUuid': session.sessionUuid,
            'promptFingerprint': null,
            'nativeDiscoveryBatch': pending.toJson(),
            'toolCallId': 'resumed:native:1',
            'toolName': 'write_file',
            'invocationIndex': 0,
          };
          final pause = AgentPauseRecord(
            runId: run.id,
            accountNamespace: 'guest',
            capability: 'native_read',
            arguments: const {'path': '/chat/second'},
            argumentsDigest: '',
            payloadDigest: '',
            permissionCategory: '',
            permissionScope: null,
            deadline: DateTime.now().add(const Duration(minutes: 1)),
            stepId: 1,
            toolCallId: 'resumed:native:1#0',
          );
          final freshDispatcher = RuntimeToolDispatcherImpl(
            registry: _UnusedRegistry(),
            gateway: gateway,
            store: DriftSessionStore(db),
            files: FakeWorkspaceFileStore(),
          );
          // Both the exact journal and the reconstructed ticket are checked;
          // no malformed continuation may reach the actual gateway.
          for (final patch in <Map<String, Object?>>[
            {'sessionUuid': 'foreign-session'},
            {'surfaceFingerprint': 'c' * 64},
            {'argumentsSha256': 'd' * 64},
            {'assistantRowId': 999999},
            {'outerToolCallId': 'foreign-outer'},
            {
              'earlierOutcomeRowIds': [999999],
            },
          ]) {
            final changed = {...pending.toJson(), ...patch};
            await store.patchSession(
              session.id,
              AgentSessionStatePatch(
                stateUpdates: {NativeDiscoveryProgress.stateKey: changed},
              ),
            );
            final altered = RuntimeV2ResumeTicket(
              run: run,
              pause: pause,
              continuation: {...continuation, 'nativeDiscoveryBatch': changed},
              token: token,
              model: scope.model,
              service: _UnusedService(),
            );
            final attempts = gateway.calls;
            try {
              expect(
                await RuntimeTurnResume(
                  store: store,
                  dispatcher: freshDispatcher,
                  gateway: gateway,
                ).resumeParked(scope, altered),
                false,
              );
            } on FormatException {
              // Identity rejection is also an explicit refusal, before I/O.
            }
            expect(gateway.calls, attempts);
          }
          await store.patchSession(
            session.id,
            AgentSessionStatePatch(
              stateUpdates: {
                NativeDiscoveryProgress.stateKey: pending.toJson(),
              },
            ),
          );
          final resumed =
              await RuntimeTurnResume(
                store: DriftSessionStore(db),
                dispatcher: freshDispatcher,
                gateway: gateway,
              ).resumeParked(
                scope,
                RuntimeV2ResumeTicket(
                  run: run,
                  pause: pause,
                  continuation: continuation,
                  token: token,
                  model: scope.model,
                  service: _UnusedService(),
                ),
              );
          expect(resumed, isTrue);
          expect(gateway.ids, ['round:native:0', 'resumed:native:1']);
          final resumedResult = (await store.activeMessages(
            session.id,
          )).singleWhere((r) => r.toolCallId == 'resumed');
          final resumedText = resumedResult.content
              .whereType<SessionTextPart>()
              .map((p) => p.text)
              .join();
          expect(resumedText, contains('first effect already committed'));
          expect(resumedResult.effect, SessionEffect.executed);
          expect(
            (await store.getSession(
              session.id,
            ))!.state.containsKey(NativeDiscoveryProgress.stateKey),
            isFalse,
          );

          final beforeRefusal = gateway.calls;
          final wrongDoor = _DeniedDiscoveryRpcSandbox();
          final beforeWrongDoor = gateway.calls;
          final rpc =
              await CodeRpcBridgeImpl(
                wrongDoor,
                freshDispatcher,
                loadStdlib: () async => '',
              ).run(
                turn: scope,
                executeCodeCallId: 'controlled-wrong-door',
                code: 'controlled RPC fixture',
              );
          expect(wrongDoor.replies, hasLength(3));
          expect(
            wrongDoor.replies.every((reply) => reply['error'] != null),
            true,
          );
          expect(rpc.toolCallsMade, 3);
          expect(gateway.calls, beforeWrongDoor);

          final invalidLast = {
            'calls': [
              {
                'name': 'write_file',
                'arguments': {'path': '/chat/valid'},
              },
              {
                'name': 'write_file',
                'arguments': {'path': '/chat/../outside'},
              },
            ],
          };
          await ToolRoundExecutor(store: store, dispatcher: dispatcher).execute(
            turn: scope,
            rawCalls: [
              const SessionToolCall(
                id: 'mixed-first',
                name: 'write_file',
                argumentsJson: '{"path":"/chat/valid"}',
              ),
              SessionToolCall(
                id: 'invalid-last',
                name: 'tool_call',
                argumentsJson: jsonEncode(invalidLast),
              ),
            ],
            interimText: '',
            policy: const TurnPolicy(maxIterations: 3),
            guard: ToolCallGuardrailController(hardStopEnabled: false),
            emit: (_) {},
          );
          expect(
            gateway.calls,
            beforeRefusal,
            reason:
                'Invalid final path refuses full mixed round before any effect',
          );
          final refused = (await store.activeMessages(session.id))
              .where(
                (row) =>
                    row.toolCallId == 'mixed-first' ||
                    row.toolCallId == 'invalid-last',
              )
              .toList();
          expect(refused, hasLength(2));
          expect(
            refused.every((row) => row.effect == SessionEffect.none),
            isTrue,
          );

          // Actual FileToolAdapter/coordinator and file capability, not a
          // synthetic receipt: two pages must grant coverage only after TOOL.
          final fileStore = FakeWorkspaceFileStore();
          await fileStore.writeText(
            scope.workspace,
            WorkspacePath.parse('/chat/pages.txt'),
            'a\nb\nc\nd',
            actor: WorkspaceActor.user,
          );
          final fileSpecs = [
            for (final name in ['read_file', 'write_file'])
              RuntimeToolSpec(
                name: name,
                functionSchema: const HermesToolSchemaCatalog().functionSchema(
                  name,
                ),
                binding: KernelAdapterBinding(name),
                parallelClass: name == 'read_file'
                    ? ToolParallelClass.pathScopedReader
                    : ToolParallelClass.pathScopedWriter,
                effectClass: name == 'read_file'
                    ? ToolEffectClass.readOnly
                    : ToolEffectClass.localWrite,
                kernelNames: {'v2_$name'},
                familyId: 'files',
              ),
            outerSpec,
          ];
          final fileSurface = ToolSurface(
            tools: fileSpecs,
            serverTools: const [],
            aliases: const {},
          );
          final fileScope = RuntimeTurnScope(
            run: run,
            session: scope.session,
            kind: scope.kind,
            model: scope.model,
            workspace: scope.workspace,
            token: token,
            surface: fileSurface,
            skillLedger: scope.skillLedger,
            skillViews: scope.skillViews,
            memoryApplier: scope.memoryApplier,
            trustedUrlFetchHosts: const {},
            attended: true,
            skillActor: scope.skillActor,
            userRequestedSkillEdit: false,
            privateChat: false,
            projectId: null,
            settings: scope.settings,
          );
          final contexts = InMemoryRuntimeRunContextRegistry()
            ..bind(run.id, fileScope);
          final fileGateway = consumptionTestGateway(
            fileStore,
            contexts,
            AgentRunRepository(db),
          );
          final observedRegistry = _ObservedRegistry();
          final fileDispatcher = RuntimeToolDispatcherImpl(
            registry: observedRegistry,
            gateway: fileGateway,
            store: store,
            files: fileStore,
          );
          final pages = {
            'calls': [
              {
                'name': 'read_file',
                'arguments': {
                  'path': '/chat/pages.txt',
                  'offset': 1,
                  'limit': 2,
                },
              },
              {
                'name': 'read_file',
                'arguments': {
                  'path': '/chat/pages.txt',
                  'offset': 3,
                  'limit': 2,
                },
              },
            ],
          };
          await ToolRoundExecutor(
            store: store,
            dispatcher: fileDispatcher,
          ).execute(
            turn: fileScope,
            rawCalls: [
              SessionToolCall(
                id: 'pages',
                name: 'tool_call',
                argumentsJson: jsonEncode(pages),
              ),
            ],
            interimText: '',
            policy: const TurnPolicy(maxIterations: 3),
            guard: ToolCallGuardrailController(hardStopEnabled: false),
            emit: (_) {},
          );
          expect(observedRegistry.errors, isEmpty);
          final pageResult = (await store.activeMessages(
            session.id,
          )).singleWhere((row) => row.toolCallId == 'pages');
          expect(
            pageResult.display.outcome,
            SessionToolOutcome.ok,
            reason: pageResult.content
                .whereType<SessionTextPart>()
                .map((p) => p.text)
                .join(),
          );
          expect(
            ((await store.getSession(
                  session.id,
                ))!.state['adapter.files.file_reads']
                as Map?)?['/chat/pages.txt'],
            containsPair('baseline', true),
          );

          await store.append(session.id, [
            SessionMessageDraft(
              role: SessionRole.assistant,
              kind: SessionMessageKind.normal,
              content: const [],
              turnRunId: run.id,
              toolCalls: const [
                SessionToolCall(
                  id: 'after-pages',
                  name: 'write_file',
                  argumentsJson:
                      '{"path":"/chat/pages.txt","content":"replacement"}',
                ),
              ],
            ),
          ]);
          final replacement = await fileDispatcher.dispatchRaw(
            fileScope,
            toolCallId: 'after-pages',
            toolName: 'write_file',
            arguments: const {
              'path': '/chat/pages.txt',
              'content': 'replacement',
            },
          );
          expect(
            replacement.outcome,
            SessionToolOutcome.ok,
            reason:
                'Exact two-page delivered receipt must authorize overwrite only after outer TOOL commit',
          );

          await fileStore.writeText(
            scope.workspace,
            WorkspacePath.parse('/chat/unpublished.txt'),
            'a\nb\nc\nd',
            actor: WorkspaceActor.user,
          );
          final unpublished = {
            'calls': [
              {
                'name': 'read_file',
                'arguments': {
                  'path': '/chat/unpublished.txt',
                  'offset': 1,
                  'limit': 2,
                },
              },
              {
                'name': 'read_file',
                'arguments': {
                  'path': '/chat/unpublished.txt',
                  'offset': 3,
                  'limit': 2,
                },
              },
            ],
          };
          store.failPublic = true;
          await expectLater(
            ToolRoundExecutor(store: store, dispatcher: fileDispatcher).execute(
              turn: fileScope,
              rawCalls: [
                SessionToolCall(
                  id: 'unpublished',
                  name: 'tool_call',
                  argumentsJson: jsonEncode(unpublished),
                ),
              ],
              interimText: '',
              policy: const TurnPolicy(maxIterations: 3),
              guard: ToolCallGuardrailController(hardStopEnabled: false),
              emit: (_) {},
            ),
            throwsStateError,
          );
          store.failPublic = false;
          final coverage =
              (await store.getSession(
                    session.id,
                  ))!.state['adapter.files.file_reads']
                  as Map;
          expect(coverage.containsKey('/chat/unpublished.txt'), isFalse);
          expect(
            (await store.activeMessages(
              session.id,
            )).any((r) => r.toolCallId == 'unpublished'),
            isFalse,
          );
          await RuntimeTurnResume(
            store: store,
            dispatcher: fileDispatcher,
            gateway: _UnusedGateway(),
          ).repairInterrupted(fileScope);
          await store.patchSession(
            session.id,
            AgentSessionStatePatch(activeTurnRunId: run.id),
          );
          await store.append(session.id, [
            SessionMessageDraft(
              role: SessionRole.assistant,
              kind: SessionMessageKind.normal,
              content: const [],
              turnRunId: run.id,
              toolCalls: const [
                SessionToolCall(
                  id: 'after-unpublished',
                  name: 'write_file',
                  argumentsJson:
                      '{"path":"/chat/unpublished.txt","content":"must refuse"}',
                ),
              ],
            ),
          ]);
          final refusedWrite = await fileDispatcher.dispatchRaw(
            fileScope,
            toolCallId: 'after-unpublished',
            toolName: 'write_file',
            arguments: const {
              'path': '/chat/unpublished.txt',
              'content': 'must refuse',
            },
          );
          expect(refusedWrite.outcome, SessionToolOutcome.error);
          // Inner complete pages are valid, but an outer spill delivers only
          // a preview. The actual adapter must not publish their read baseline.
          store.failPublic = false;
          final spillDispatcher = RuntimeToolDispatcherImpl(
            registry: observedRegistry,
            gateway: fileGateway,
            store: store,
            files: fileStore,
            budget: const ToolResultBudget(
              defaultResultChars: 1,
              previewChars: 1,
            ),
          );
          await ToolRoundExecutor(
            store: store,
            dispatcher: spillDispatcher,
          ).execute(
            turn: fileScope,
            rawCalls: [
              SessionToolCall(
                id: 'spilled-pages',
                name: 'tool_call',
                argumentsJson: jsonEncode(unpublished),
              ),
            ],
            interimText: '',
            policy: const TurnPolicy(maxIterations: 3),
            guard: ToolCallGuardrailController(hardStopEnabled: false),
            emit: (_) {},
          );
          final spilledRow = (await store.activeMessages(
            session.id,
          )).singleWhere((row) => row.toolCallId == 'spilled-pages');
          expect(
            spilledRow.content
                .whereType<SessionTextPart>()
                .map((p) => p.text)
                .join(),
            hasLength(1),
          );
          expect(observedRegistry.errors, isEmpty);
          final afterSpill =
              (await store.getSession(
                    session.id,
                  ))!.state['adapter.files.file_reads']
                  as Map?;
          expect(afterSpill?['/chat/unpublished.txt'], isNull);
          final stillRefused = await fileDispatcher.dispatchRaw(
            fileScope,
            toolCallId: 'after-unpublished',
            toolName: 'write_file',
            arguments: const {
              'path': '/chat/unpublished.txt',
              'content': 'must refuse',
            },
          );
          expect(stillRefused.outcome, SessionToolOutcome.error);

          expect(
            (await fileStore.readText(
              scope.workspace,
              WorkspacePath.parse('/chat/unpublished.txt'),
            )).text,
            'a\nb\nc\nd',
          );
        }
      },
    );
  }
}
