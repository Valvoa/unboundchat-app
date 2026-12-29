// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/agent/runtime/contracts/turn_analytics.dart';
import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/agent/code/agent_code_sandbox.dart';
import 'package:unboundchat/services/agent/runtime/code/code_rpc_bridge.dart';
import 'package:unboundchat/services/agent/runtime/contracts/capability_gateway.dart';
import 'package:unboundchat/services/agent/runtime/contracts/session_store.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/loop/tool_dispatcher.dart';
import 'package:unboundchat/services/agent/runtime/tools/web/web_tool_family.dart';
import 'package:unboundchat/services/agent/runtime/loop/tool_guardrails.dart';
import 'package:unboundchat/services/agent/runtime/loop/tool_round_executor.dart';
import 'package:unboundchat/services/agent/trace/agent_tool_fault.dart';
import 'package:unboundchat/services/agent/trace/agent_trace.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';

import '../../../../../helpers/fake_workspace_file_store.dart';

class _Trace extends NoopAgentRunTrace {
  final records = <AgentTraceRecord>[];
  @override
  void record(
    AgentTraceKind kind, {
    AgentTraceStatus? status,
    String? name,
    String? callId,
    String? parentCallId,
    int? attempt,
    int? durationMs,
    String? faultCode,
    String? errorMessage,
    String? errorOrigin,
    Map<String, Object?> data = const {},
  }) => records.add(
    AgentTraceRecord(
      runId: 'run',
      seq: records.length,
      at: DateTime.utc(2026),
      elapsedMs: 0,
      kind: kind,
      status: status,
      name: name,
      callId: callId,
      parentCallId: parentCallId,
      attempt: attempt,
      durationMs: durationMs,
      faultCode: faultCode,
      errorMessage: errorMessage,
      errorOrigin: errorOrigin,
      data: data,
    ),
  );
}

class _Sink implements AgentToolFaultSink {
  final faults = <AgentToolFault>[];
  @override
  void report(AgentToolFault fault) => faults.add(fault);
}

class _Turn extends Fake implements RuntimeTurnScope {
  _Turn(this.session, this.surface, {TurnAnalytics? analytics})
    : analytics = analytics ?? TurnAnalytics();
  @override
  final AgentSessionRecord session;
  @override
  final TurnAnalytics analytics;
  @override
  final ToolSurface surface;
  @override
  final _Trace trace = _Trace();
  @override
  final token = AgentRunCancellationToken(runId: 1, syncId: 'run');
  @override
  UnifiedModel get model => const UnifiedModel(
    id: 'model',
    name: 'Model',
    provider: ApiProviderType.openRouter,
  );
  @override
  WorkspaceScopeBinding get workspace =>
      const WorkspaceScopeBinding(conversationId: 1);
  @override
  AgentRun get run => AgentRun(
    id: 1,
    title: '',
    query: '',
    runType: 'agent_v2',
    status: AgentRunStatus.running,
    createdAt: DateTime.utc(2026),
    updatedAt: DateTime.utc(2026),
    localRevision: 1,
    pendingSync: false,
    isDeleted: false,
    syncId: 'run',
  );
}

class _Registry extends Fake implements ToolRegistry {
  @override
  ToolAdapter? adapter(String id) =>
      id == 'web_search' ? const WebSearchToolAdapter() : null;
}

class _Store extends Fake implements SessionStore {
  final session = AgentSessionRecord(
    id: 1,
    sessionUuid: 'session',
    kind: AgentSessionKind.chat,
    conversationId: 1,
    compressionCount: 0,
    counters: const SessionNudgeCounters(),
    todos: const [],
    state: const {},
    createdAt: DateTime.utc(2026),
    updatedAt: DateTime.utc(2026),
  );
  final rows = <SessionMessage>[];
  @override
  Future<AgentSessionRecord?> getSession(int id) async => session;
  @override
  Future<List<SessionMessage>> activeMessages(int id) async => rows;
  @override
  Future<List<SessionMessage>> append(
    int id,
    List<SessionMessageDraft> drafts, {
    AgentSessionStatePatch Function(List<SessionMessage>)? statePatch,
  }) async {
    final inserted = [
      for (final draft in drafts)
        SessionMessage(
          id: rows.length + 1,
          sessionId: id,
          seq: rows.length + 1,
          role: draft.role,
          kind: draft.kind,
          content: draft.content,
          toolCalls: draft.toolCalls,
          toolCallId: draft.toolCallId,
          toolName: draft.toolName,
          turnRunId: draft.turnRunId,
          active: true,
          display: draft.display,
          effect: draft.effect,
          createdAt: DateTime.utc(2026),
        ),
    ];
    rows.addAll(inserted);
    return inserted;
  }
}

class _Gateway extends Fake implements RuntimeCapabilityGateway {
  bool dispatched = true;
  Future<AgentCapabilityResult> Function(KernelInvocationRequest) reply =
      (_) async => AgentCapabilityResult.ok({'value': 42});
  @override
  AgentPermissionDecision preview(
    RuntimeTurnScope turn,
    String name,
    Map<String, Object?> arguments,
  ) => AgentPermissionDecision.allow;
  @override
  Future<KernelInvocationResult> invoke(
    KernelInvocationRequest request,
  ) async => KernelInvocationResult(
    kernelName: request.kernelName,
    result: await reply(request),
    purity: AgentCapabilityPurity.pureRead,
    dispatched: dispatched,
  );
}

class _Sandbox extends Fake implements AgentCodeRpcSandbox {
  @override
  Future<CodeRunResult> runWithRpc(
    CodeRunRequest request,
    CodeRpcHandler handler, {
    required bool Function() clockPaused,
  }) async {
    final response = await handler('read_file', {'path': '/chat/private'});
    return CodeRunResult(
      ok: true,
      result: null,
      console: const [],
      outputFiles: const [],
      stdout: jsonEncode(response),
      elapsedMs: 1,
      timedOut: false,
    );
  }
}

RuntimeToolSpec _spec(String name, {bool adapter = false}) => RuntimeToolSpec(
  name: name,
  functionSchema: const {},
  binding: adapter
      ? KernelAdapterBinding(name)
      : KernelDirectBinding('v2_$name'),
  parallelClass: ToolParallelClass.barrier,
  effectClass: ToolEffectClass.readOnly,
  kernelNames: {'v2_$name'},
  familyId: 'test',
);

void main() {
  const representatives = {
    'web_search': 'web',
    'browser_navigate': 'browser',
    'read_file': 'files',
    'document_write': 'documents',
    'vision_analyze': 'media',
    'execute_code': 'code',
    'terminal': 'ssh',
    'mcp__google_drive__list': 'google',
    'mcp__SYNTHETIC_PRIVATE__tool': 'mcp',
    'memory': 'memory',
    'skills_list': 'skills',
    'tasks': 'tasks',
    'cronjob': 'schedule',
    'delegate_task': 'delegate',
    'clarify': 'core',
  };
  for (final entry in representatives.entries) {
    for (final origin in ['auto', 'composer', 'permission', 'scheduled']) {
      test(
        '${entry.value} execution attributes $origin without content',
        () async {
          final store = _Store();
          final turn = _Turn(
            store.session,
            ToolSurface(
              tools: [_spec(entry.key)],
              aliases: const {},
              serverTools: const [],
            ),
            analytics: TurnAnalytics(
              composerAsked: origin == 'composer',
              permissionAllowed: origin == 'permission',
              scheduled: origin == 'scheduled',
            ),
          );
          final observed = Completer<void>();
          final features = <String>[];
          final expected =
              'tool_${entry.value}_${origin == 'auto' ? 'auto' : 'asked'}';
          final dispatcher = RuntimeToolDispatcherImpl(
            registry: _Registry(),
            gateway: _Gateway(),
            store: store,
            files: FakeWorkspaceFileStore(),
            recordFeature: (feature) {
              features.add(feature);
              if (feature == expected) observed.complete();
            },
          );
          await store.append(1, [
            SessionMessageDraft(
              role: SessionRole.assistant,
              kind: SessionMessageKind.normal,
              content: const [],
              toolCalls: [
                SessionToolCall(
                  id: 'local',
                  name: entry.key,
                  argumentsJson: '{}',
                ),
              ],
            ),
          ]);
          await dispatcher.dispatchRaw(
            turn,
            toolCallId: 'local',
            toolName: entry.key,
            arguments: const {},
          );
          await observed.future;
          expect(features, contains(expected));
          expect(features.join(','), isNot(contains('SYNTHETIC_PRIVATE')));
          turn.token.cancel();
        },
      );
    }
  }
  test(
    'every family member uses a fixed family; unknown names are dropped',
    () {
      const names = {
        'web_extract': 'web',
        'browser_anything': 'browser',
        'write_file': 'files',
        'patch': 'files',
        'search_files': 'files',
        'file_manage': 'files',
        'pdf_read': 'files',
        'ocr_extract': 'documents',
        'ui_annotate': 'documents',
        'image_generate': 'media',
        'text_to_speech': 'media',
        'transcribe_audio': 'media',
        'process': 'ssh',
        'ssh_download': 'ssh',
        'ssh_upload': 'ssh',
        'mcp__gmail__list': 'google',
        'tool_search': 'mcp',
        'tool_describe': 'mcp',
        'tool_call': 'mcp',
        'session_search': 'memory',
        'skill_view': 'skills',
        'skill_manage': 'skills',
        'reminder': 'tasks',
        'send_notification': 'tasks',
        'todo_list': 'core',
      };
      for (final entry in names.entries) {
        expect(toolAnalyticsFamily(entry.key), entry.value);
      }
      expect(toolAnalyticsFamily('SYNTHETIC_PRIVATE'), isNull);
    },
  );

  for (final (name, adapter) in [
    ('read_file', false),
    ('web_search', false),
    ('web_search', true),
  ]) {
    test(
      'executed $name adapter=$adapter records fixed feature names',
      () async {
        final store = _Store();
        final turn = _Turn(
          store.session,
          ToolSurface(
            tools: [_spec(name, adapter: adapter)],
            aliases: const {},
            serverTools: const [],
          ),
        );
        final features = <String>[];
        final dispatcher = RuntimeToolDispatcherImpl(
          registry: _Registry(),
          gateway: _Gateway(),
          store: store,
          files: FakeWorkspaceFileStore(),
          recordFeature: features.add,
        );
        expect(features, isEmpty);
        await store.append(1, [
          SessionMessageDraft(
            role: SessionRole.assistant,
            kind: SessionMessageKind.normal,
            content: const [],
            toolCalls: [
              SessionToolCall(id: 'local', name: name, argumentsJson: '{}'),
            ],
          ),
        ]);
        final outcome = await dispatcher.dispatchRaw(
          turn,
          toolCallId: 'local',
          toolName: name,
          arguments: adapter ? const {'query': 'synthetic query'} : const {},
        );
        await Future<void>.delayed(Duration.zero);
        expect(outcome.outcome, SessionToolOutcome.ok);
        expect(
          features,
          name == 'web_search'
              ? ['agent_mode', 'tool_web_auto', 'web_search']
              : ['agent_mode', 'tool_files_auto'],
        );
        turn.token.cancel();
      },
    );
  }

  test('a refused kernel call records no feature', () async {
    final store = _Store();
    final turn = _Turn(
      store.session,
      ToolSurface(
        tools: [_spec('read_file')],
        aliases: const {},
        serverTools: const [],
      ),
    );
    final features = <String>[];
    final gateway = _Gateway()..dispatched = false;
    final dispatcher = RuntimeToolDispatcherImpl(
      registry: _Registry(),
      gateway: gateway,
      store: store,
      files: FakeWorkspaceFileStore(),
      recordFeature: features.add,
    );
    await store.append(1, [
      const SessionMessageDraft(
        role: SessionRole.assistant,
        kind: SessionMessageKind.normal,
        content: [],
        toolCalls: [
          SessionToolCall(id: 'local', name: 'read_file', argumentsJson: '{}'),
        ],
      ),
    ]);
    await dispatcher.dispatchRaw(
      turn,
      toolCallId: 'local',
      toolName: 'read_file',
      arguments: const {},
    );
    expect(features, isEmpty);
    turn.token.cancel();
  });

  test('throwing feature recorder cannot break execution', () async {
    final store = _Store();
    final turn = _Turn(
      store.session,
      ToolSurface(
        tools: [_spec('read_file')],
        aliases: const {},
        serverTools: const [],
      ),
    );
    final dispatcher = RuntimeToolDispatcherImpl(
      registry: _Registry(),
      gateway: _Gateway(),
      store: store,
      files: FakeWorkspaceFileStore(),
      recordFeature: (_) => throw StateError('recorder unavailable'),
    );
    await store.append(1, [
      const SessionMessageDraft(
        role: SessionRole.assistant,
        kind: SessionMessageKind.normal,
        content: [],
        toolCalls: [
          SessionToolCall(id: 'local', name: 'read_file', argumentsJson: '{}'),
        ],
      ),
    ]);
    final outcome = await dispatcher.dispatchRaw(
      turn,
      toolCallId: 'local',
      toolName: 'read_file',
      arguments: const {},
    );
    expect(outcome.outcome, SessionToolOutcome.ok);
    turn.token.cancel();
  });

  for (final scenario in [
    'ok',
    'returned',
    'thrown',
    'timeout',
    'cancelled',
    'late',
    'policy',
    'user_denied',
    'invalid',
  ]) {
    test('round captures $scenario once with the real cause', () async {
      final store = _Store();
      final turn = _Turn(
        store.session,
        ToolSurface(
          tools: [_spec('read_file')],
          aliases: const {},
          serverTools: const [],
          dispatchWhitelist: scenario == 'policy' ? const {} : null,
        ),
      );
      final sink = _Sink();
      final gateway = _Gateway();
      final dispatcher = RuntimeToolDispatcherImpl(
        registry: _Registry(),
        gateway: gateway,
        store: store,
        files: FakeWorkspaceFileStore(),
        faultSink: () => sink,
      );
      final waiting = Completer<AgentCapabilityResult>();
      final entered = Completer<void>();
      gateway.reply = (_) async {
        entered.complete();
        return switch (scenario) {
          'returned' => AgentCapabilityResult.failure('real service cause'),
          'thrown' => throw StateError('real thrown cause'),
          'timeout' => throw TimeoutException('real deadline cause'),
          'user_denied' => const AgentCapabilityResult(
            data: {'error_type': 'permission_denied'},
            error: 'Permission denied.',
          ),
          'late' => await waiting.future,
          _ => AgentCapabilityResult.ok({'value': 42}),
        };
      };
      if (scenario == 'cancelled') turn.token.cancel();
      final done = ToolRoundExecutor(store: store, dispatcher: dispatcher)
          .execute(
            turn: turn,
            rawCalls: [
              SessionToolCall(
                id: 'call',
                name: 'read_file',
                argumentsJson: scenario == 'invalid'
                    ? '['
                    : '{"path":"/chat/private"}',
              ),
            ],
            interimText: '',
            policy: TurnPolicy.live,
            guard: ToolCallGuardrailController(hardStopEnabled: false),
            emit: (_) {},
          );
      if (scenario == 'late') {
        await entered.future;
        turn.token.cancel();
        waiting.complete(
          AgentCapabilityResult.ok({'value': 'late private result'}),
        );
      }
      await done;
      final records = turn.trace.records;
      expect(records, hasLength(2));
      expect(records.first.kind, AgentTraceKind.toolCall);
      expect(records.first.name, 'read_file');
      expect(
        records.first.data['arguments'],
        scenario == 'invalid' ? {} : {'path': '/chat/private'},
      );
      final result = records.last;
      expect(result.kind, AgentTraceKind.toolResult);
      final status = switch (scenario) {
        'ok' => AgentTraceStatus.ok,
        'timeout' => AgentTraceStatus.timeout,
        'cancelled' || 'late' => AgentTraceStatus.cancelled,
        'policy' || 'user_denied' => AgentTraceStatus.denied,
        _ => AgentTraceStatus.error,
      };
      expect(result.status, status);
      expect(result.durationMs, isNonNegative);
      expect(
        result.data['result'],
        (store.rows.last.content.single as SessionTextPart).text,
      );
      if (scenario == 'thrown') {
        expect(result.errorMessage, contains('real thrown cause'));
      }
      if (scenario == 'timeout') {
        expect(result.errorMessage, contains('real deadline cause'));
        expect(result.data['unknownEffect'], true);
      }
      expect(
        sink.faults,
        hasLength(
          const {
                'returned',
                'thrown',
                'timeout',
                'policy',
                'invalid',
              }.contains(scenario)
              ? 1
              : 0,
        ),
      );
      if (sink.faults.isNotEmpty) {
        expect(sink.faults.single.modelId, 'model');
        // Fault metadata uses the provider family token, not the Dart enum name.
        expect(sink.faults.single.providerId, 'openrouter');
      }
    });
  }
  for (final (field, invalid) in [
    ('path', false),
    ('path', true),
    ('review_open_probe', true),
  ]) {
    test(
      'native admission classifies ${invalid ? 'invalid' : 'missing'} $field',
      () async {
        final store = _Store();
        final turn = _Turn(
          store.session,
          ToolSurface(
            tools: [
              const RuntimeToolSpec(
                name: 'tool_call',
                functionSchema: {},
                binding: NativeDiscoveryBinding(),
                parallelClass: ToolParallelClass.barrier,
                effectClass: ToolEffectClass.external,
                kernelNames: {},
                familyId: 'discovery',
              ),
              RuntimeToolSpec(
                name: 'read_file',
                functionSchema: {
                  'type': 'function',
                  'function': {
                    'name': 'read_file',
                    'description': 'Read',
                    'parameters': {
                      'type': 'object',
                      'properties': {
                        field: {'type': 'string'},
                      },
                      'required': [field],
                    },
                  },
                },
                binding: const KernelDirectBinding('v2_read_file'),
                parallelClass: ToolParallelClass.barrier,
                effectClass: ToolEffectClass.readOnly,
                kernelNames: const {'v2_read_file'},
                familyId: 'files',
              ),
            ],
            aliases: const {},
            serverTools: const [],
          ),
        );
        final sink = _Sink();
        final dispatcher = RuntimeToolDispatcherImpl(
          registry: _Registry(),
          gateway: _Gateway(),
          store: store,
          files: FakeWorkspaceFileStore(),
          faultSink: () => sink,
        );
        await ToolRoundExecutor(store: store, dispatcher: dispatcher).execute(
          turn: turn,
          rawCalls: [
            SessionToolCall(
              id: 'call',
              name: 'tool_call',
              argumentsJson: jsonEncode({
                'calls': [
                  {
                    'name': 'read_file',
                    'arguments': invalid
                        ? {field: 987654}
                        : {'image_url': 'private-value'},
                  },
                ],
              }),
            ),
          ],
          interimText: '',
          policy: TurnPolicy.live,
          guard: ToolCallGuardrailController(hardStopEnabled: false),
          emit: (_) {},
        );
        final result = turn.trace.records.last;
        expect(
          result.faultCode,
          invalid ? 'arguments_invalid' : 'arguments_missing',
        );
        expect(result.errorOrigin, 'round.native_admission.$field');
        expect(result.errorMessage, isNot(contains('987654')));
        expect(result.errorMessage, isNot(contains('private-value')));
        expect(sink.faults.single.stage, AgentFaultStage.arguments);
        if (field == 'review_open_probe') {
          await _expectOpenNativeOriginOnWire(sink.faults.single);
        }
      },
    );
  }

  test('trace and sink use the measured execution duration', () async {
    final store = _Store();
    final turn = _Turn(
      store.session,
      ToolSurface(
        tools: [_spec('read_file')],
        aliases: const {},
        serverTools: const [],
      ),
    );
    final sink = _Sink();
    final dispatcher = RuntimeToolDispatcherImpl(
      registry: _Registry(),
      gateway: _Gateway(),
      store: store,
      files: FakeWorkspaceFileStore(),
      faultSink: () => sink,
    );
    dispatcher.startToolTrace(turn, 'call', 'read_file', const {});
    await Future<void>.delayed(const Duration(milliseconds: 20));
    dispatcher.finishToolTrace(
      turn,
      'call',
      const ToolExecutionOutcome(
        content: '{"error":"real cause"}',
        outcome: SessionToolOutcome.error,
        effect: SessionEffect.none,
        display: {'durationMs': 7},
      ),
    );
    expect(turn.trace.records.last.durationMs, 7);
    expect(sink.faults.single.durationMs, 7);
  });

  test('real code RPC dispatch has its code cell parent ID', () async {
    final store = _Store();
    final turn = _Turn(
      store.session,
      ToolSurface(
        tools: [_spec('execute_code'), _spec('read_file')],
        aliases: const {},
        serverTools: const [],
      ),
    );
    final gateway = _Gateway();
    final dispatcher = RuntimeToolDispatcherImpl(
      registry: _Registry(),
      gateway: gateway,
      store: store,
      files: FakeWorkspaceFileStore(),
    );
    final bridge = CodeRpcBridgeImpl(
      _Sandbox(),
      dispatcher,
      loadStdlib: () async => '',
      loadPdf: () async => '',
      loadPdfWorker: () async => '',
      loadXlsx: () async => '',
    );
    gateway.reply = (request) async {
      if (request.kernelName != 'v2_execute_code') {
        return AgentCapabilityResult.ok({'content': 'nested result'});
      }
      final code = await bridge.run(
        turn: turn,
        executeCodeCallId: 'cell',
        code: 'print(1)',
      );
      return AgentCapabilityResult.ok(code.toToolData());
    };
    await ToolRoundExecutor(store: store, dispatcher: dispatcher).execute(
      turn: turn,
      rawCalls: const [
        SessionToolCall(id: 'cell', name: 'execute_code', argumentsJson: '{}'),
      ],
      interimText: '',
      policy: TurnPolicy.live,
      guard: ToolCallGuardrailController(hardStopEnabled: false),
      emit: (_) {},
    );
    final nested = turn.trace.records
        .where((record) => record.name == 'read_file')
        .toList();
    expect(nested, hasLength(2));
    expect(nested.first.parentCallId, 'cell');
    expect(nested.last.parentCallId, 'cell');
    expect(nested.last.status, AgentTraceStatus.ok);
    expect(turn.trace.records, hasLength(4));
  });
}

Future<void> _expectOpenNativeOriginOnWire(AgentToolFault fault) async {
  TestWidgetsFlutterBinding.ensureInitialized();
  SharedPreferences.setMockInitialValues({
    AnalyticsService.enabledPreferenceKey: true,
    'analytics_enabled_explicit': true,
  });
  var now = DateTime.utc(2026, 11, 22);
  final sent = <Map<String, dynamic>>[];
  final analytics = AnalyticsService(
    emitRemotely: true,
    clock: () => now,
    authBootstrap: () async => null,
    rpc: (_, params) async {
      if (params['p_event'] == 'agent.tool_fault.failed') sent.add(params);
      return 'recorded';
    },
  );
  addTearDown(analytics.dispose);
  await analytics.initialize();
  await analytics.recordAgentToolFault(fault);
  final queued = analytics.pendingLogsForTesting.single;
  now = now.add(const Duration(minutes: 10));
  await analytics.flushForTesting();
  expect([
    queued['fields'],
    sent.single['p_fields'],
  ], everyElement(containsPair('origin', 'round_native_admission')));
}
