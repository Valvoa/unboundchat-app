// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';
import 'package:unboundchat/services/agent/runtime/tools/browser/browser_tool_family.dart';
import 'package:unboundchat/services/agent/runtime/loop/browser_progress_guard.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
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
import 'package:unboundchat/services/agent/runtime/contracts/session_store.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/loop/tool_dispatcher.dart';
import 'package:unboundchat/services/agent/runtime/loop/tool_guardrails.dart';
import 'package:unboundchat/services/agent/runtime/loop/tool_round_executor.dart';
import 'package:unboundchat/services/agent/runtime/session/drift_session_store.dart';
import 'package:unboundchat/services/agent/runtime/tools/tool_schema_catalog_adapter.dart';
import '../../../../../helpers/test_database.dart';
import '../../../../../helpers/fake_workspace_file_store.dart';
import '../../../../../helpers/runtime_privacy_fixture.dart';

class _Registry extends Fake implements ToolRegistry {
  @override
  ToolAdapter? adapter(String adapterId) => adapterId == 'browser'
      ? BrowserToolAdapter('browser', () => throw UnimplementedError())
      : null;
}

class _Gateway extends Fake implements RuntimeCapabilityGateway {
  _Gateway(this.response);
  final Map<String, Object?> response;
  final calls = <String>[];
  @override
  AgentCapabilityDefinition? definition(String name) => null;
  @override
  Future<void> recordSearchSourceUrls(
    RuntimeTurnScope turn,
    Iterable<String> urls,
  ) async {}
  @override
  AgentPermissionDecision preview(
    RuntimeTurnScope turn,
    String name,
    Map<String, Object?> args,
  ) => AgentPermissionDecision.allow;
  @override
  Future<KernelInvocationResult> invoke(KernelInvocationRequest request) async {
    calls.add(request.kernelName);
    if (response['guard_only'] == true && request.kernelName != 'other') {
      final index = calls.length;
      return KernelInvocationResult(
        kernelName: request.kernelName,
        result: BrowserGuardedCapabilityResult(
          data: {
            'session_id': 's1',
            'text': 'Panel',
            'progressed': true,
            'targets_changed': false,
            'state_digest': '${index % 2}' * 64,
            'pre_state_digest': '${(index + 1) % 2}' * 64,
            'action_target_digest': 'a' * 32,
            'outcome': {'navigated': false, 'changed_refs': const []},
          },
          targetIdentities: {'e$index': 'a' * 32},
          interactiveNodeCount: 1,
        ),
        purity: AgentCapabilityPurity.sideEffecting,
        dispatched: true,
      );
    }
    return KernelInvocationResult(
      kernelName: request.kernelName,
      result: AgentCapabilityResult.ok(
        response['targets_changed'] == false
            ? {
                ...response,
                'outcome': {
                  'navigated': false,
                  'changed_refs': [request.arguments['ref']],
                },
              }
            : calls.length == 1
            ? response
            : {'status': 'ok'},
      ),
      purity: AgentCapabilityPurity.sideEffecting,
      dispatched: true,
    );
  }
}

void main() {
  test('stable form edits stay in the batch (review 8)', () {
    final fence = BrowserBatchFence();
    for (final name in [
      'browser_type',
      'browser_select',
      'browser_check',
      'browser_scroll',
    ]) {
      fence.begin();
      fence.record(
        name,
        {},
        const ToolExecutionOutcome(
          content:
              '{"targets_changed":false,"outcome":{"navigated":false,"changed_refs":["e4"]}}',
          outcome: SessionToolOutcome.ok,
          effect: SessionEffect.executed,
        ),
      );
      expect(fence.skip('browser_click'), isNull, reason: name);
    }
  });
  for (final native in [false, true]) {
    for (final response in <String, Map<String, Object?>>{
      'round7 private guard channel': {'guard_only': true},
      'round3 item1 login fields': {'targets_changed': false},
      'SPA target change': {'targets_changed': true},
      'progress blocked': {},
      'navigation': {
        'outcome': {'navigated': true},
      },
      'tab switch': {'tab_changed': true},
      'tabs tool switch': {},
      'popup receipt': {
        'new_tab_ids': ['opaque-child'],
      },
      'native popup limit': {'popup_limit': 'popup_unsupported'},
      'dialog': {'error_type': 'dialog_pending'},
      'inspected dialog': {'status': 'dialog_pending', 'pending': true},
      'manual hand-back': {'status': 'user_took_over'},
      'pending approval': {'status': 'pending_confirmation'},
      'upload assignment': {'status': 'assigned'},
      'unknown submit': {'outcome_unknown': true},
    }.entries) {
      test(
        '${native ? 'native' : 'direct'} ${response.key} saves every skipped browser call and leaves other tools alone',
        () async {
          final tabsSwitch = response.key == 'tabs tool switch';
          final upload = response.key == 'upload assignment';
          final privateGuard = response.key == 'round7 private guard channel';
          final db = createTestDatabase();
          addTearDown(db.close);
          final store = DriftSessionStore(db);
          final run = await AgentRunRepository(
            db,
          ).createRun(query: '', title: '', runType: 'agent_v2');
          var session = await store.createSession(kind: AgentSessionKind.child);
          await store.patchSession(
            session.id,
            AgentSessionStatePatch(
              activeTurnRunId: run.id,
              stateUpdates: privateGuard
                  ? {
                      'adapter.browser.sessionId': 's1',
                      'adapter.browser.runId': run.id,
                      'adapter.browser.memoryRunId': run.id,
                    }
                  : const {},
            ),
          );
          session = (await store.getSession(session.id))!;
          final privacy = RuntimePrivacyFixture(
            db.localDataIdentity,
            enabled: true,
          );
          final token = AgentRunCancellationToken(
            runId: run.id,
            syncId: run.syncId!,
            localDataIdentity: db.localDataIdentity,
            admissionBarrier: privacy.barrier,
            privacyPolicy: await privacy.read(db.localDataIdentity),
            accountWriteAllowed: (_) => true,
          );
          addTearDown(token.dispose);
          RuntimeToolSpec spec(String name) => RuntimeToolSpec(
            name: name,
            functionSchema: name == 'other'
                ? {
                    'type': 'function',
                    'function': {
                      'name': 'other',
                      'description': 'Other tool',
                      'parameters': {'type': 'object', 'properties': {}},
                    },
                  }
                : const HermesToolSchemaCatalog().functionSchema(name),
            binding: privateGuard && name != 'other'
                ? const KernelAdapterBinding('browser')
                : KernelDirectBinding(name),
            parallelClass: ToolParallelClass.barrier,
            effectClass: ToolEffectClass.external,
            kernelNames: {name},
            familyId: name == 'other' ? 'other' : 'browser',
          );
          final surface = ToolSurface(
            tools: [
              spec('browser_click'),
              spec('browser_tabs'),
              spec('browser_type'),
              spec('browser_upload'),
              spec('other'),
              if (native)
                const RuntimeToolSpec(
                  name: 'tool_call',
                  functionSchema: {},
                  binding: NativeDiscoveryBinding(),
                  parallelClass: ToolParallelClass.barrier,
                  effectClass: ToolEffectClass.readOnly,
                  kernelNames: {},
                  familyId: 'native_discovery',
                ),
            ],
            serverTools: [],
            aliases: {},
          );
          final ledger = SkillReadLedger();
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
          final gateway = _Gateway(response.value);
          final dispatcher = RuntimeToolDispatcherImpl(
            registry: _Registry(),
            gateway: gateway,
            store: store,
            files: FakeWorkspaceFileStore(),
          );
          final login = response.key == 'round3 item1 login fields';
          final entries = privateGuard
              ? [
                  for (var i = 0; i < 8; i++)
                    {
                      'name': 'browser_click',
                      'arguments': {'ref': 'e$i'},
                    },
                  {'name': 'other', 'arguments': <String, Object?>{}},
                ]
              : tabsSwitch
              ? [
                  {
                    'name': 'browser_tabs',
                    'arguments': {'action': 'switch', 'tab_id': 'opaque-child'},
                  },
                  {
                    'name': 'browser_click',
                    'arguments': {'ref': 'e2'},
                  },
                  {'name': 'other', 'arguments': <String, Object?>{}},
                ]
              : login
              ? [
                  {
                    'name': 'browser_type',
                    'arguments': {'ref': 'e4', 'text': 'sample'},
                  },
                  {
                    'name': 'browser_type',
                    'arguments': {'ref': 'e5', 'text': 'sample'},
                  },
                  {
                    'name': 'browser_click',
                    'arguments': {'ref': 'e6'},
                  },
                ]
              : [
                  {
                    'name': upload ? 'browser_upload' : 'browser_click',
                    'arguments': {
                      'ref': 'e1',
                      if (upload) 'path': '/chat/proof.txt',
                    },
                  },
                  {
                    'name': 'browser_click',
                    'arguments': {'ref': 'e2'},
                  },
                  {'name': 'other', 'arguments': <String, Object?>{}},
                ];
          final calls = native
              ? [
                  SessionToolCall(
                    id: 'outer',
                    name: 'tool_call',
                    argumentsJson: jsonEncode({'calls': entries}),
                  ),
                ]
              : [
                  for (var i = 0; i < entries.length; i++)
                    SessionToolCall(
                      id: 'call$i',
                      name: entries[i]['name'] as String,
                      argumentsJson: jsonEncode(entries[i]['arguments']),
                    ),
                ];
          final guard = ToolCallGuardrailController(hardStopEnabled: true);
          if (response.key == 'progress blocked') {
            for (var i = 0; i < 8; i++) {
              guard.afterCall(
                'browser_click',
                {},
                const ToolExecutionOutcomeView('{}', SessionToolOutcome.error),
              );
            }
          }
          await ToolRoundExecutor(store: store, dispatcher: dispatcher).execute(
            turn: turn,
            rawCalls: calls,
            interimText: '',
            policy: TurnPolicy.live,
            guard: guard,
            emit: (_) {},
          );
          final rows = (await store.activeMessages(
            session.id,
          )).where((row) => row.role == SessionRole.tool).toList();
          if (native) {
            final body = rows.single.content
                .whereType<SessionTextPart>()
                .map((part) => part.text)
                .join();
            final result = jsonDecode(body) as Map;
            final results = result['results'] as List;
            expect(results, hasLength(privateGuard ? 9 : 3));
            if (privateGuard) {
              expect((results[7] as Map)['result'], contains('revisiting'));
              expect(body, isNot(contains('target_identities')));
            } else {
              expect(
                (results[1] as Map)['result'],
                login ? isNot(contains('skipped')) : contains('skipped'),
              );
            }
            if (login) {
              expect((results[2] as Map)['result'], isNot(contains('skipped')));
            }
          } else {
            expect(rows, hasLength(privateGuard ? 9 : 3));
            if (privateGuard) {
              expect(
                rows[7].content.whereType<SessionTextPart>().single.text,
                contains('revisiting'),
              );
              for (final row in rows) {
                expect(
                  row.content.whereType<SessionTextPart>().single.text,
                  isNot(contains('target_identities')),
                );
              }
            } else {
              expect(
                rows[1].effect,
                login ? SessionEffect.executed : SessionEffect.none,
              );
              expect(
                rows[1].content.whereType<SessionTextPart>().single.text,
                login ? isNot(contains('skipped')) : contains('skipped'),
              );
            }
          }
          expect(
            gateway.calls,
            privateGuard
                ? [...List.filled(7, 'agent_browser_click'), 'other']
                : tabsSwitch
                ? ['browser_tabs', 'other']
                : upload
                ? ['browser_upload', 'other']
                : login
                ? ['browser_type', 'browser_type', 'browser_click']
                : response.key == 'progress blocked'
                ? ['other']
                : native && response.key == 'unknown submit'
                ? ['browser_click']
                : ['browser_click', 'other'],
          );
        },
      );
    }
  }
}
