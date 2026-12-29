// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/agent/runtime/contracts/turn_analytics.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/trace/agent_trace.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/agent/code/agent_code_sandbox.dart';
import 'package:unboundchat/services/agent/code/webview_code_sandbox.dart';
import 'package:unboundchat/services/agent/runtime/code/code_rpc_bridge.dart';
import 'package:unboundchat/services/agent/runtime/contracts/capability_gateway.dart';
import 'package:unboundchat/services/agent/runtime/contracts/session_store.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/loop/tool_dispatcher.dart';

Future<void> _until(bool Function() condition) async {
  final stop = Stopwatch()..start();
  while (!condition()) {
    if (stop.elapsed > const Duration(seconds: 10)) {
      throw TimeoutException('Expected cell deadline tick was not reached.');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  // flutter_tester drains microtasks per event, not per timer: a poll that is
  // due with the deadline tick resumes before that tick's microtasks finish.
  await Future<void>.delayed(Duration.zero);
}

class _Turn extends Fake implements RuntimeTurnScope {
  @override
  TurnAnalytics? get analytics => null;
  @override
  AgentRunTrace get trace => const NoopAgentRunTrace();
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
    syncId: 'fixture',
  );
  _Turn(this.token, this.session);
  @override
  final AgentRunCancellationToken token;
  @override
  final AgentSessionRecord session;
  @override
  final surface = ToolSurface(
    tools: [
      for (final name in ['read_file', 'write_file'])
        RuntimeToolSpec(
          name: name,
          functionSchema: const {},
          binding: KernelDirectBinding('v2_$name'),
          parallelClass: ToolParallelClass.barrier,
          effectClass: ToolEffectClass.readOnly,
          kernelNames: {'v2_$name'},
          familyId: 'fixture',
        ),
    ],
    serverTools: const [],
    aliases: const {},
  );
  @override
  UnifiedModel get model => const UnifiedModel(
    id: 'fixture',
    name: 'Fixture',
    provider: ApiProviderType.openRouter,
  );
  @override
  WorkspaceScopeBinding get workspace =>
      const WorkspaceScopeBinding(conversationId: 1);
}

class _Registry extends Fake implements ToolRegistry {}

class _Files extends Fake implements WorkspaceFileStore {}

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
      createdAt: DateTime.utc(2026, 10, 2),
    ),
  ];
}

class _Gateway extends Fake implements RuntimeCapabilityGateway {
  @override
  Future<void> recordSearchSourceUrls(
    RuntimeTurnScope turn,
    Iterable<String> urls,
  ) async {}

  _Gateway({required this.human, this.cancelAware = false});
  final bool human;
  final bool cancelAware;
  int physicalEffects = 0;
  final review = Completer<void>();
  final effect = Completer<void>();
  final entered = Completer<void>();
  @override
  AgentPermissionDecision preview(
    RuntimeTurnScope turn,
    String name,
    Map<String, Object?> args,
  ) => AgentPermissionDecision.needsConfirmation; // Preview alone is never proof.
  @override
  Future<KernelInvocationResult> invoke(KernelInvocationRequest request) async {
    if (human && request.kernelName == 'v2_read_file') {
      request.permissionWaitObserver!(true);
      if (!entered.isCompleted) entered.complete();
      try {
        if (cancelAware) {
          await Future.any([review.future, request.turn.token.cancelled]);
        } else {
          await review.future;
        }
      } finally {
        request.permissionWaitObserver!(false);
      }
    } else if (!entered.isCompleted) {
      entered.complete();
    }
    if (cancelAware && request.turn.token.isCancelled) {
      return KernelInvocationResult(
        kernelName: request.kernelName,
        result: AgentCapabilityResult.ok({'error': 'Cancelled'}),
        purity: AgentCapabilityPurity.pureRead,
        dispatched: false,
      );
    }
    physicalEffects++;
    await effect.future;
    return KernelInvocationResult(
      kernelName: request.kernelName,
      result: AgentCapabilityResult.ok({'content': '42'}),
      purity: AgentCapabilityPurity.pureRead,
      dispatched: true,
    );
  }
}

({RuntimeToolDispatcherImpl dispatcher, _Turn turn}) _fixture(
  _Gateway gateway,
) {
  final now = DateTime.utc(2026, 10, 2);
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
  final dispatcher = RuntimeToolDispatcherImpl(
    registry: _Registry(),
    gateway: gateway,
    store: _Store(session),
    files: _Files(),
  );
  return (
    dispatcher: dispatcher,
    turn: _Turn(
      AgentRunCancellationToken(runId: 1, syncId: 'fixture'),
      session,
    ),
  );
}

void main() {
  test(
    'execution-control fault returns SandboxError without stopping the turn',
    () async {
      final gateway = _Gateway(human: true, cancelAware: true);
      final fixture = _fixture(gateway);
      final handle = _BrokenControlHandle();
      final bridge = CodeRpcBridgeImpl(
        WebViewCodeSandbox(factory: () => handle),
        fixture.dispatcher,
        loadStdlib: () async => '',
      );
      final result = await bridge.run(
        turn: fixture.turn,
        executeCodeCallId: 'execute',
        code: 'await tools.read_file({});',
      );
      expect(result.error?['name'], 'SandboxError');
      expect(result.cancelled, false);
      expect(result.timedOut, false);
      expect(fixture.turn.token.isCancelled, false);
      expect(gateway.physicalEffects, 0);
      expect(handle.stopped, true);
    },
  );

  test(
    'native dispatcher excludes real approval waits from the cell budget',
    () async {
      final gateway = _Gateway(human: true, cancelAware: true);
      final fixture = _fixture(gateway);
      final handle = _NativeApprovalHandle();
      var elapsed = Duration.zero;
      var reads = 0;
      final bridge = CodeRpcBridgeImpl(
        WebViewCodeSandbox(
          factory: () => handle,
          rpcElapsedTime: () {
            reads++;
            return elapsed;
          },
        ),
        fixture.dispatcher,
        loadStdlib: () async => '',
      );
      var returned = false;
      final run = bridge
          .run(
            turn: fixture.turn,
            executeCodeCallId: 'execute',
            code: 'await tools.read_file({});',
            wallClock: const Duration(seconds: 1),
          )
          .then((result) {
            returned = true;
            return result;
          });
      try {
        await gateway.entered.future;
        await _until(() => reads > 0);
        elapsed = const Duration(milliseconds: 1400);
        final before = reads;
        await _until(() => reads > before);
        expect(returned, false);
        expect(handle.stopped, false);
        gateway.review.complete();
        gateway.effect.complete();
        final result = await run;
        expect(result.timedOut, false);
        expect(result.cancelled, false);
        expect(fixture.turn.token.isCancelled, false);
        expect(gateway.physicalEffects, 1);
      } finally {
        if (!gateway.review.isCompleted) gateway.review.complete();
        if (!gateway.effect.isCompleted) gateway.effect.complete();
        await run;
      }
    },
  );
}

class _NativeApprovalHandle
    implements CodeRpcWebViewHandle, CodeStoppingWebViewHandle {
  final reply = Completer<Map<String, dynamic>>();
  bool stopped = false;
  @override
  Future<Map<String, dynamic>> run(CodeRunRequest request) =>
      throw UnimplementedError();
  @override
  Future<Map<String, dynamic>> runWithRpc(
    CodeRunRequest request,
    CodeRpcHandler handler,
  ) {
    handler('read_file', {}).then(
      (result) {
        if (!reply.isCompleted) reply.complete({'ok': true, 'stdout': '42'});
      },
      onError: (Object error, StackTrace stack) {
        if (!reply.isCompleted) reply.completeError(error, stack);
      },
    );
    return reply.future;
  }

  @override
  void stopExecution() {
    stopped = true;
  }

  @override
  Future<void> dispose() async {}
}

class _BrokenControlHandle extends _NativeApprovalHandle
    implements CodeExecutionWebViewHandle {
  @override
  final CodeExecutionControl executionControl = _BrokenControl();
  @override
  Map<String, Object?>? get executionFailure => null;
  @override
  Future<Map<String, dynamic>> runWithRpc(
    CodeRunRequest request,
    CodeRpcHandler handler,
  ) {
    request.onExecutionControl?.call(executionControl);
    return super.runWithRpc(request, handler);
  }
}

class _BrokenControl implements CodeExecutionControl {
  @override
  bool get supported => true;
  @override
  bool get isPaused => false;
  @override
  set onRevoked(void Function()? value) {}
  @override
  Future<void> pause() async => throw StateError('controlled_pause_failure');
  @override
  Future<void> resume() async {}
}
