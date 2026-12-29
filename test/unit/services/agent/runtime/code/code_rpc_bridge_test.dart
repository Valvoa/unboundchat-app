// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/agent/runtime/contracts/turn_analytics.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/trace/agent_trace.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/services/background/background_streaming_service.dart';
import 'package:unboundchat/core/database/tables.dart' show AgentRunStatus;
import 'package:unboundchat/services/agent/runtime/contracts/run_context_registry.dart';
import 'package:unboundchat/services/agent/code/webview_code_sandbox.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/agent/code/agent_code_sandbox.dart';
import 'package:unboundchat/services/agent/runtime/code/code_rpc_bridge.dart';
import 'package:unboundchat/services/agent/runtime/code/execute_code_tool.dart';
import 'package:unboundchat/services/agent/runtime/session/session_wire_serializer.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_client.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/contracts/capability_gateway.dart';
import 'package:unboundchat/services/agent/runtime/contracts/session_store.dart';
import 'package:unboundchat/services/agent/runtime/loop/tool_dispatcher.dart';

part 'code_cell_timeout_tests.dart';
part 'code_flood_measurement_tests.dart';

class _Turn extends Fake implements RuntimeTurnScope {
  @override
  TurnAnalytics? get analytics => null;
  @override
  AgentRunTrace get trace => const NoopAgentRunTrace();
  _Turn(this.surface, this.token, {this.sessionRecord});
  @override
  final ToolSurface surface;
  @override
  final AgentRunCancellationToken token;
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
  final AgentSessionRecord? sessionRecord;
  @override
  AgentSessionRecord get session => sessionRecord!;
  @override
  UnifiedModel get model => const UnifiedModel(
    id: 'test',
    name: 'Test',
    provider: ApiProviderType.openRouter,
  );
  @override
  WorkspaceScopeBinding get workspace =>
      const WorkspaceScopeBinding(conversationId: 1);
}

class _Gateway extends Fake implements RuntimeCapabilityGateway {
  @override
  Future<void> recordSearchSourceUrls(
    RuntimeTurnScope turn,
    Iterable<String> urls,
  ) async {}

  final steps = <String>[];
  @override
  AgentPermissionDecision preview(
    RuntimeTurnScope turn,
    String name,
    Map<String, Object?> args,
  ) => AgentPermissionDecision.allow;
  @override
  Future<KernelInvocationResult> invoke(KernelInvocationRequest request) async {
    steps.add(request.kernelCallId);
    return KernelInvocationResult(
      kernelName: request.kernelName,
      result: AgentCapabilityResult.ok(
        request.kernelName == 'v2_web_extract'
            ? {
                'results': [
                  {'url': request.arguments['url'], 'content': 'page'},
                ],
              }
            : {'content': request.arguments['path']},
      ),
      purity: AgentCapabilityPurity.pureRead,
      dispatched: true,
    );
  }
}

class _Store extends Fake implements SessionStore {
  _Store(this.session);
  final AgentSessionRecord session;
  @override
  Future<AgentSessionRecord?> getSession(int id) async => session;
  @override
  Future<List<SessionMessage>> activeMessages(int id) async => [
    SessionMessage(
      id: 1,
      sessionId: id,
      seq: 1,
      role: SessionRole.assistant,
      kind: SessionMessageKind.normal,
      content: const [],
      toolCalls: const [
        SessionToolCall(
          id: 'execute',
          name: 'execute_code',
          argumentsJson: '{}',
        ),
      ],
      active: true,
      createdAt: DateTime.utc(2026, 9, 27),
    ),
  ];
}

class _Registry extends Fake implements ToolRegistry {}

class _Files extends Fake implements WorkspaceFileStore {}

class _Kernel extends Fake implements KernelInvoker {}

class _State extends Fake implements ToolAdapterState {}

class _Sandbox implements AgentCodeRpcSandbox {
  _Sandbox(this.script);
  final Future<CodeRunResult> Function(CodeRunRequest, CodeRpcHandler) script;

  @override
  Future<CodeRunResult> run(CodeRunRequest request) =>
      throw UnimplementedError();

  @override
  Future<CodeRunResult> runWithRpc(
    CodeRunRequest request,
    CodeRpcHandler handler, {
    required bool Function() clockPaused,
  }) => script(request, handler);
}

class _Dispatcher implements RuntimeToolDispatcher {
  _Dispatcher(this.reply);
  final Map<String, Object?> Function(String, Map<String, Object?>) reply;
  final ids = <String>[];
  @override
  Future<ToolExecutionOutcome> dispatch(
    RuntimeTurnScope turn, {
    required String toolCallId,
    required String toolName,
    required Map<String, Object?> arguments,
  }) async {
    ids.add(toolCallId);
    return ToolExecutionOutcome(
      content: jsonEncode(reply(toolName, arguments)),
      outcome: SessionToolOutcome.ok,
      effect: SessionEffect.none,
    );
  }
}

ToolSurface _surface(Iterable<String> names) => ToolSurface(
  tools: [
    for (final name in names)
      RuntimeToolSpec(
        name: name,
        functionSchema: const {},
        binding: KernelDirectBinding('v2_$name'),
        parallelClass: ToolParallelClass.barrier,
        effectClass: ToolEffectClass.readOnly,
        kernelNames: {'v2_$name'},
        familyId: 'test',
        untrustedOutput: name == 'web_extract',
      ),
  ],
  serverTools: const [],
  aliases: const {},
);

CodeRunResult _ok(String stdout) => CodeRunResult(
  ok: true,
  result: null,
  console: const [],
  stdout: stdout,
  outputFiles: const [],
  elapsedMs: 1,
  timedOut: false,
);

void main() {
  codeCellTimeoutTests();
  codeFloodMeasurementTests();
  final token = AgentRunCancellationToken(runId: 1, syncId: 'run');

  test('RPC cells allow 300 seconds but reject longer requests', () {
    expect(
      () => CodeRunRequest(code: 'print(1)', timeoutMs: 300000, rpc: true),
      returnsNormally,
    );
    expect(
      () => CodeRunRequest(code: 'print(1)', timeoutMs: 300001, rpc: true),
      throwsArgumentError,
    );
  });

  test('20 read_file calls collapse to one printed answer', () async {
    final dispatcher = _Dispatcher((_, args) => {'content': args['path']});
    final bridge = CodeRpcBridgeImpl(
      _Sandbox((request, handler) async {
        final rows = <String>[];
        for (var i = 0; i < 20; i++) {
          final result = await handler('read_file', {'path': '/chat/$i'});
          rows.add(result['content'] as String);
        }
        return _ok(rows.where((row) => row.endsWith('/19')).single);
      }),
      dispatcher,
      loadStdlib: () async => '',
    );
    final result = await bridge.run(
      turn: _Turn(_surface(['read_file']), token),
      executeCodeCallId: 'call',
      code: 'print(answer)',
    );
    expect(result.stdout, '/chat/19');
    expect(result.toolCallsMade, 20);
    expect(result.rpcCalls, hasLength(20));
    expect(dispatcher.ids.first, 'call:rpc:1');
    expect(dispatcher.ids.last, 'call:rpc:20');
    expect(result.toToolData(), isNot(contains('rpcCalls')));
  });

  test('SheetJS is loaded only when source names XLSX', () async {
    var loads = 0;
    final requests = <CodeRunRequest>[];
    final bridge = CodeRpcBridgeImpl(
      _Sandbox((request, handler) async {
        requests.add(request);
        return _ok('done');
      }),
      _Dispatcher((_, _) => {}),
      loadStdlib: () async => '',
      loadXlsx: () async {
        loads++;
        return 'sheetjs source';
      },
    );
    for (final code in ['print(1)', 'print(XLSX.version)']) {
      await bridge.run(
        turn: _Turn(_surface([]), token),
        executeCodeCallId: 'call',
        code: code,
      );
    }
    expect(loads, 1);
    expect(requests[0].xlsxSource, isEmpty);
    expect(requests[1].xlsxSource, 'sheetjs source');
  });

  test(
    'RPC child id reaches the kernel and the parent assistant row',
    () async {
      final now = DateTime.utc(2026, 9, 27);
      final session = AgentSessionRecord(
        id: 1,
        sessionUuid: 'session',
        kind: AgentSessionKind.chat,
        compressionCount: 0,
        counters: const SessionNudgeCounters(),
        todos: const [],
        state: const {},
        createdAt: now,
        updatedAt: now,
      );
      final gateway = _Gateway();
      final dispatcher = RuntimeToolDispatcherImpl(
        registry: _Registry(),
        gateway: gateway,
        store: _Store(session),
        files: _Files(),
      );
      final bridge = CodeRpcBridgeImpl(
        _Sandbox((request, handler) async {
          final row = await handler('read_file', {'path': '/chat/a'});
          return _ok(row['content'] as String);
        }),
        dispatcher,
        loadStdlib: () async => '',
      );
      final result = await bridge.run(
        turn: _Turn(_surface(['read_file']), token, sessionRecord: session),
        executeCodeCallId: 'execute',
        code: 'print(result)',
      );
      expect(result.stdout, '/chat/a');
      expect(gateway.steps, ['execute:rpc:1#0']);
      expect(result.rpcCalls.single['outcome'], 'ok');
    },
  );

  test('execute_code adapter keeps RPC audit out of model text', () async {
    final context = ToolInvocationContext(
      toolCallId: 'execute',
      toolName: 'execute_code',
      arguments: const {'code': 'print(1)'},
      rawArguments: '{}',
      turn: _Turn(ToolSurface.empty, token),
      kernel: _Kernel(),
      state: _State(),
    );
    final outcome = await const ExecuteCodeToolAdapter().completeAfterRestart(
      context,
      pausedInvocationIndex: 0,
      pausedResult: KernelInvocationResult(
        kernelName: 'v2_execute_code',
        result: AgentCapabilityResult.ok({
          'stdout': 'done',
          'tool_calls_made': 1,
          'rpcCalls': [
            {'tool': 'read_file', 'outcome': 'ok', 'durationMs': 2},
          ],
        }),
        purity: AgentCapabilityPurity.sideEffecting,
        dispatched: true,
      ),
      earlierInvocationResults: const [],
    );
    expect(outcome.content, isNot(contains('rpcCalls')));
    expect(outcome.display['rpcCalls'] as List, hasLength(1));
  });

  test(
    'execute_code preserves structured script errors instead of throwing',
    () async {
      final context = ToolInvocationContext(
        toolCallId: 'execute',
        toolName: 'execute_code',
        arguments: const {'code': 'missingFunction()'},
        rawArguments: '{}',
        turn: _Turn(ToolSurface.empty, token),
        kernel: _Kernel(),
        state: _State(),
      );
      final outcome = await const ExecuteCodeToolAdapter().completeAfterRestart(
        context,
        pausedInvocationIndex: 0,
        pausedResult: KernelInvocationResult(
          kernelName: 'v2_execute_code',
          result: AgentCapabilityResult.ok({
            'stdout': '',
            'tool_calls_made': 1,
            'error': {
              'name': 'ReferenceError',
              'message': 'Sources is not defined',
              'line': 1,
            },
            'rpcCalls': [
              {'tool': 'skill_view', 'outcome': 'ok'},
            ],
          }),
          purity: AgentCapabilityPurity.sideEffecting,
          dispatched: true,
        ),
        earlierInvocationResults: const [],
      );
      expect(outcome.outcome, SessionToolOutcome.error);
      expect((jsonDecode(outcome.content) as Map)['error'], {
        'name': 'ReferenceError',
        'message': 'Sources is not defined',
        'line': 1,
      });
      expect(outcome.display['rpcCalls'], hasLength(1));
    },
  );

  test('web_extract JSON stays usable inside a script', () async {
    final now = DateTime.utc(2026, 9, 27);
    final session = AgentSessionRecord(
      id: 1,
      sessionUuid: 'session',
      kind: AgentSessionKind.chat,
      compressionCount: 0,
      counters: const SessionNudgeCounters(),
      todos: const [],
      state: const {},
      createdAt: now,
      updatedAt: now,
    );
    final gateway = _Gateway();
    final dispatcher = RuntimeToolDispatcherImpl(
      registry: _Registry(),
      gateway: gateway,
      store: _Store(session),
      files: _Files(),
    );
    final bridge = CodeRpcBridgeImpl(
      _Sandbox((request, handler) async {
        final result = await handler('web_extract', {
          'url': 'https://example.test',
        });
        return _ok((result['results'] as List).length.toString());
      }),
      dispatcher,
      loadStdlib: () async => '',
    );
    final result = await bridge.run(
      turn: _Turn(_surface(['web_extract']), token, sessionRecord: session),
      executeCodeCallId: 'execute',
      code: 'print(result)',
    );
    expect(result.stdout, '1');
    expect(gateway.steps, ['execute:rpc:1#0']);
  });

  test('disallowed tools and an ungranted terminal never dispatch', () async {
    final dispatcher = _Dispatcher((_, _) => {'ok': true});
    final bridge = CodeRpcBridgeImpl(
      _Sandbox((request, handler) async {
        final search = await handler('web_search', {'query': 'x'});
        final terminal = await handler('terminal', {'command': 'pwd'});
        final missing = await handler('memory', {});
        return _ok(jsonEncode([search, terminal, missing]));
      }),
      dispatcher,
      loadStdlib: () async => '',
    );
    final result = await bridge.run(
      turn: _Turn(_surface(['web_search']), token),
      executeCodeCallId: 'call',
      code: 'print(answer)',
    );
    expect(result.stdout, contains('Tool unavailable'));
    expect(dispatcher.ids, isEmpty);
  });

  test('terminal dispatches only when the frozen surface grants it', () async {
    final dispatcher = _Dispatcher(
      (_, _) => {'output': 'ready', 'exit_code': 0},
    );
    final bridge = CodeRpcBridgeImpl(
      _Sandbox((request, handler) async {
        final result = await handler('terminal', {'command': 'pwd'});
        return _ok(result['output'] as String);
      }),
      dispatcher,
      loadStdlib: () async => '',
    );
    final result = await bridge.run(
      turn: _Turn(_surface(['terminal']), token),
      executeCodeCallId: 'execute',
      code: 'print(result)',
    );
    expect(result.stdout, 'ready');
    expect(dispatcher.ids, ['execute:rpc:1']);
  });

  test('50 call limit is enforced before dispatch', () async {
    final dispatcher = _Dispatcher((_, _) => {'ok': true});
    final bridge = CodeRpcBridgeImpl(
      _Sandbox((request, handler) async {
        Map<String, Object?> last = {};
        for (var i = 0; i < 51; i++) {
          last = await handler('read_file', {'path': '/chat/a'});
        }
        return _ok(jsonEncode(last));
      }),
      dispatcher,
      loadStdlib: () async => '',
    );
    final result = await bridge.run(
      turn: _Turn(_surface(['read_file']), token),
      executeCodeCallId: 'call',
      code: 'print(answer)',
    );
    expect(result.toolCallsMade, 50);
    expect(result.stdout, contains('Tool call limit'));
    expect(dispatcher.ids, hasLength(50));
  });

  test('stdout keeps Hermes head and tail', () {
    final clipped = truncateCodeStdout('a' * 40000 + 'b' * 40000, 50000);
    expect(clipped.truncated, true);
    expect(clipped.text, startsWith('a' * 20000));
    expect(clipped.text, endsWith('b' * 30000));
    expect(clipped.text, contains('30000 bytes omitted'));
  });

  test('real grounded-citations script runs with fake tools', () async {
    final node = await Process.run('node', ['--version']);
    if (node.exitCode != 0) return;
    final source = await File(
      'assets/agent_skills/research/grounded-citations/scripts/sources.js',
    ).readAsString();
    final files = <String, String>{};
    final dispatcher = _Dispatcher((tool, args) {
      if (tool == 'skill_view') return {'content': source};
      final path = args['path'] as String;
      if (tool == 'read_file') {
        return files.containsKey(path)
            ? {'content': files[path]}
            : {'error': 'File not found'};
      }
      files[path] = args['content'] as String;
      return {'ok': true};
    });
    final bridge = CodeRpcBridgeImpl(
      _Sandbox((request, handler) async {
        final viewed = await handler('skill_view', {
          'name': 'grounded-citations',
          'file_path': 'scripts/sources.js',
        });
        const nodeSource = r'''
const readline = require('node:readline');
const pending = new Map(); let next = 0;
readline.createInterface({input:process.stdin}).on('line', line => {
  const msg = JSON.parse(line); const resolve = pending.get(msg.id);
  if (resolve) { pending.delete(msg.id); resolve(msg.result); }
});
const tools = new Proxy({}, {get:(_,tool)=>args=>new Promise(resolve=>{
  const id=++next; pending.set(id,resolve);
  process.stdout.write(JSON.stringify({id,tool,args})+'\n');
})});
const logs=[]; const console={log:(...args)=>logs.push(args.join(' '))};
(async()=>{
  const source=JSON.parse(process.argv[1]);
  await new Function('tools','console',source+'\nreturn (async()=>{await Sources.reset(); await Sources.add("https://example.test/a"); await Sources.list();})()')(tools,console);
  process.stdout.write(JSON.stringify({done:true,stdout:logs.join('\n')})+'\n');
  process.exit(0);
})().catch(error=>{process.stdout.write(JSON.stringify({done:true,error:String(error)})+'\n');process.exit(1)});
''';
        final child = await Process.start('node', [
          '-e',
          nodeSource,
          jsonEncode(viewed['content']),
        ]);
        final done = Completer<String>();
        child.stdout
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .listen((line) async {
              final msg = (jsonDecode(line) as Map).cast<String, Object?>();
              if (msg['done'] == true) {
                done.complete(
                  msg['error']?.toString() ?? msg['stdout'] as String,
                );
              } else {
                final result = await handler(
                  msg['tool'] as String,
                  (msg['args'] as Map).cast<String, Object?>(),
                );
                child.stdin.writeln(
                  jsonEncode({'id': msg['id'], 'result': result}),
                );
              }
            });
        final stdout = await done.future.timeout(const Duration(seconds: 10));
        await child.exitCode;
        return _ok(stdout);
      }),
      dispatcher,
      loadStdlib: () async => '',
    );
    final result = await bridge.run(
      turn: _Turn(_surface(['skill_view', 'read_file', 'write_file']), token),
      executeCodeCallId: 'citations',
      code: source,
    );
    expect(result.stdout, contains('[1] https://example.test/a'));
    expect(result.rpcCalls.first['tool'], 'skill_view');
    expect(result.rpcCalls.map((call) => call['tool']), contains('write_file'));
    expect(files['/chat/.citations/ledger.json'], contains('example.test/a'));
  });
}
