// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/agent/runtime/contracts/turn_analytics.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';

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
import 'package:unboundchat/services/agent/code/code_sandbox_process_owner.dart';
import 'package:unboundchat/services/agent/code/playwright_code_sandbox.dart';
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
      throw TimeoutException('Expected owned fixture phase was not reached.');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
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
  _Turn(this.surface, this.token, this.session);
  @override
  final ToolSurface surface;
  @override
  final AgentRunCancellationToken token;
  @override
  final AgentSessionRecord session;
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
      active: true,
      createdAt: DateTime.utc(2026, 10, 2),
      toolCalls: const [
        SessionToolCall(
          id: 'execute',
          name: 'execute_code',
          argumentsJson: '{}',
        ),
      ],
    ),
  ];
}

class _Files extends Fake implements WorkspaceFileStore {}

class _Registry extends Fake implements ToolRegistry {}

class _Gateway extends Fake implements RuntimeCapabilityGateway {
  @override
  Future<void> recordSearchSourceUrls(
    RuntimeTurnScope turn,
    Iterable<String> urls,
  ) async {}

  _Gateway(this.effect);
  final Future<KernelInvocationResult> Function(KernelInvocationRequest) effect;
  @override
  AgentPermissionDecision preview(
    RuntimeTurnScope turn,
    String name,
    Map<String, Object?> args,
  ) => AgentPermissionDecision.needsConfirmation;
  @override
  Future<KernelInvocationResult> invoke(KernelInvocationRequest request) =>
      effect(request);
}

KernelInvocationResult _ok(KernelInvocationRequest request) =>
    KernelInvocationResult(
      kernelName: request.kernelName,
      result: AgentCapabilityResult.ok({'content': 'ready'}),
      purity: AgentCapabilityPurity.pureRead,
      dispatched: true,
    );
ToolSurface _surface() => ToolSurface(
  tools: [
    const RuntimeToolSpec(
      name: 'read_file',
      functionSchema: {},
      binding: KernelDirectBinding('v2_read_file'),
      parallelClass: ToolParallelClass.barrier,
      effectClass: ToolEffectClass.readOnly,
      kernelNames: {'v2_read_file'},
      familyId: 'fixture',
    ),
  ],
  serverTools: const [],
  aliases: const {},
);

class _FixtureClock {
  Duration elapsed = Duration.zero;
  var reads = 0;
  Duration read() {
    reads++;
    return elapsed;
  }

  Future<void> advance(Duration amount) async {
    await _until(() => reads > 0);
    final before = reads;
    elapsed += amount;
    await _until(() => reads > before);
  }
}

class _ObservedSandbox extends PlaywrightCodeSandbox {
  _ObservedSandbox(
    PlaywrightCodePaths paths, {
    required Future<void> Function(CodeSandboxProcessOwner) onOwnerReady,
  }) : this._(paths, onOwnerReady, _FixtureClock());
  _ObservedSandbox._(
    PlaywrightCodePaths paths,
    Future<void> Function(CodeSandboxProcessOwner) onOwnerReady,
    this.clock,
  ) : super(
        paths: paths,
        onOwnerReady: onOwnerReady,
        rpcElapsedTime: clock.read,
      );
  final _FixtureClock clock;
  final refundObserved = Completer<void>();
  final control = Completer<CodeSandboxProcessOwner>();
  final observedControl = Completer<_ObservedControl>();
  @override
  Future<CodeRunResult> runWithRpc(
    CodeRunRequest request,
    CodeRpcHandler handler, {
    required bool Function() clockPaused,
  }) => super.runWithRpc(
    CodeRunRequest(
      code: request.code,
      timeoutMs: request.timeoutMs,
      inputs: request.inputs,
      rpc: request.rpc,
      cancellationSignal: request.cancellationSignal,
      onWorkTimeout: request.onWorkTimeout,
      onAdmissionClosed: request.onAdmissionClosed,
      stdlibSource: request.stdlibSource,
      pdfSource: request.pdfSource,
      pdfWorkerSource: request.pdfWorkerSource,
      xlsxSource: request.xlsxSource,
      onExecutionControl: (value) {
        final owner = value as CodeSandboxProcessOwner;
        control.complete(owner);
        final observed = _ObservedControl(owner);
        observedControl.complete(observed);
        request.onExecutionControl?.call(observed);
      },
    ),
    handler,
    clockPaused: () {
      final paused = clockPaused();
      if (paused && !refundObserved.isCompleted) refundObserved.complete();
      return paused;
    },
  );
}

class _ObservedControl implements CodeExecutionControl {
  _ObservedControl(this.owner);
  final CodeSandboxProcessOwner owner;
  var pauseCalls = 0;
  var resumeCalls = 0;
  @override
  bool get supported => owner.supported;
  @override
  bool get isPaused => owner.isPaused;
  @override
  set onRevoked(void Function()? callback) => owner.onRevoked = callback;
  Future<void> _observe(
    String action,
    Future<void> Function() operation,
  ) async {
    try {
      await operation();
    } on CodeSandboxOwnershipException catch (error, stack) {
      stdout.writeln(
        jsonEncode({
          'proof': 'bridge-control-refusal',
          'unit': owner.receipt?['unit'],
          'action': action,
          'stage': error.stage?.name,
          'reason': error.reason?.name,
        }),
      );
      Error.throwWithStackTrace(error, stack);
    }
  }

  @override
  Future<void> pause() {
    pauseCalls++;
    return _observe('pause', owner.pause);
  }

  @override
  Future<void> resume() {
    resumeCalls++;
    return _observe('resume', owner.resume);
  }
}

void main() {
  final node = Platform.environment['UNBOUND_TEST_NODE'];
  final chromium = Platform.environment['UNBOUND_TEST_CHROMIUM'];
  final available = Platform.isLinux && node != null && chromium != null;
  PlaywrightCodePaths paths() => PlaywrightCodePaths(
    node: node!,
    helper: '${Directory.current.path}/linux/browser/sandbox.mjs',
    chromium: chromium!,
  );
  Future<void> captureReady(CodeSandboxProcessOwner owned) async {
    final receipt = owned.receipt!;
    final group = receipt['cgroup'] as String;
    final caps = <String, String>{
      for (final name in ['memory.max', 'memory.swap.max', 'pids.max'])
        name: File('$group/$name').readAsStringSync().trim(),
    };
    final births = <Map<String, Object?>>[];
    for (final text in File('$group/cgroup.procs').readAsLinesSync()) {
      if (text.isEmpty) {
        continue;
      }
      final pid = int.parse(text);
      final stat = File('/proc/$pid/stat').readAsStringSync();
      final birth = stat.substring(stat.lastIndexOf(')') + 2).split(' ')[19];
      final member = File('/proc/$pid/cgroup').readAsLinesSync();
      final again = File('/proc/$pid/stat').readAsStringSync();
      expect(again.substring(again.lastIndexOf(')') + 2).split(' ')[19], birth);
      expect(
        member,
        contains('0::${group.substring('/sys/fs/cgroup'.length)}'),
      );
      births.add({'pid': pid, 'birth': birth});
    }
    expect(caps, {
      'memory.max': '${2 * 1024 * 1024 * 1024}',
      'memory.swap.max': '0',
      'pids.max': '128',
    });
    final proof = {
      'proof': 'code-owner-ready',
      'receipt': receipt,
      'actualCaps': caps,
      'births': births,
    };
    // Exact local kernel ownership metadata, never code or application data.
    stdout.writeln(jsonEncode(proof));
    final capture = Platform.environment['UNBOUND_TEST_CODE_OWNER_CAPTURE_DIR'];
    if (capture != null) {
      final marker = File('$capture/${owned.nonce}-ready.json');
      await File(
        '${marker.path}.writing',
      ).writeAsString(jsonEncode(proof), flush: true);
      await File('${marker.path}.writing').rename(marker.path);
      final ack = File('$capture/${owned.nonce}-ack.json');
      // Test/qualifier enrollment only. Production has no monitor dependency.
      // The original live unit stays owned while the qualifier pins its FD.
      await _until(ack.existsSync);
      final text = ack.readAsStringSync();
      expect(text.length, lessThanOrEqualTo(8192));
      final captured = jsonDecode(text) as Map<String, dynamic>;
      expect(captured['unit'], receipt['unit']);
      expect(captured['invocation'], receipt['invocation']);
      expect(captured['dev'], receipt['dev']);
      expect(captured['ino'], receipt['ino']);
      expect(captured['actualCaps'], caps);
      expect(captured['originalGuardianFdPinned'], true);
    }
  }

  Future<CodeSandboxProcessOwner> owner() async {
    final owned = await CodeSandboxProcessOwner.start(
      node: node!,
      guardian:
          '${Directory.current.path}/linux/browser/code_process_owner.mjs',
      lifetime: const Duration(seconds: 40),
    );
    try {
      await captureReady(owned);
      return owned;
    } on Object {
      await owned.close();
      rethrow;
    }
  }

  Future<void> pauseWithOwnedDiagnostic(CodeSandboxProcessOwner owned) async {
    try {
      await owned.pause();
    } on CodeSandboxOwnershipException catch (error, stack) {
      stdout.writeln(
        jsonEncode({
          'proof': 'code-owner-control-refusal',
          'unit': owned.receipt?['unit'],
          'stage': error.stage?.name,
          'reason': error.reason?.name,
        }),
      );
      Error.throwWithStackTrace(error, stack);
    }
  }

  String kernel(CodeSandboxProcessOwner owned, String file) =>
      File('${owned.receipt!['cgroup']}/$file').readAsStringSync().trim();
  int cpu(CodeSandboxProcessOwner owned) => int.parse(
    RegExp(
      r'^usage_usec (\d+)$',
      multiLine: true,
    ).firstMatch(kernel(owned, 'cpu.stat'))!.group(1)!,
  );

  test(
    'kernel freezes real Node Chromium worker and popup graph then resumes',
    () async {
      final owned = await owner();
      addTearDown(owned.close);
      final firstStage = Completer<String>(),
          response = Completer<Map<String, dynamic>>();
      var calls = 0;
      final messages = owned.messages.listen(
        (value) {
          if (value['type'] == 'tool_rpc') {
            calls++;
            if (!firstStage.isCompleted) firstStage.complete('rpc');
            owned.send({
              'type': 'tool_rpc_result',
              'id': value['id'],
              'result': {'ok': true},
            });
          } else if (!response.isCompleted) {
            response.complete(value);
            if (!firstStage.isCompleted) firstStage.complete('terminal');
          }
        },
        onError: (Object error, StackTrace stack) {
          if (!response.isCompleted) {
            response.complete({
              'error': {
                'name': error.runtimeType.toString(),
                'message': 'Owned fixture stream failed.',
              },
            });
          }
          if (!firstStage.isCompleted) firstStage.complete('stream-error');
        },
        onDone: () {
          if (!firstStage.isCompleted) firstStage.complete('stream-done');
        },
      );
      addTearDown(messages.cancel);
      owned.send({
        'id': 1,
        'inputs': [],
        'chromium': chromium,
        'rpc': true,
        'code': '''
const popup = window.open('about:blank');
if (!popup) throw new Error('actual popup missing');
popup.document.write('<script>setInterval(()=>{let n=0;for(let i=0;i<50000;i++)n+=i;},5)</scr'+'ipt>');
const worker = new Worker(URL.createObjectURL(new Blob(['setInterval(()=>{let n=0;for(let i=0;i<50000;i++)n+=i;postMessage(n)},5)'], {type:'text/javascript'})));
let workerTicks=0; worker.onmessage=()=>workerTicks++;
for(let i=0;i<80;i++){ await tools.read_file({path:'/chat/heartbeat'}); await new Promise(r=>setTimeout(r,10)); }
worker.terminate(); popup.close(); print(workerTicks > 0 ? 'graph-live' : 'worker-missing');
''',
      });
      final stage = await firstStage.future;
      // Only controlled local fixture data is included; never production code,
      // credentials, provider responses, or an unbounded stdout transcript.
      final terminal = response.isCompleted
          ? jsonEncode(await response.future)
          : 'none';
      final diagnostic = terminal.length > 600
          ? terminal.substring(0, 600)
          : terminal;
      expect(
        stage,
        'rpc',
        reason: 'First native stage: $stage; terminal: $diagnostic',
      );
      await _until(() => calls >= 4);
      expect(kernel(owned, 'memory.max'), '${2 * 1024 * 1024 * 1024}');
      expect(kernel(owned, 'memory.swap.max'), '0');
      expect(kernel(owned, 'pids.max'), '128');
      expect(kernel(owned, 'cgroup.procs').split('\n').length, greaterThan(2));
      final before = cpu(owned);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(cpu(owned), greaterThan(before));
      await pauseWithOwnedDiagnostic(owned);
      expect(owned.isPaused, true);
      expect(kernel(owned, 'cgroup.freeze'), '1');
      final frozenCpu = cpu(owned);
      await Future<void>.delayed(const Duration(milliseconds: 180));
      expect(
        cpu(owned),
        frozenCpu,
        reason: 'all native descendants must stop scheduling',
      );
      final resumed = owned.resume();
      expect(
        owned.isPaused,
        false,
        reason: 'refund is cleared before asynchronous thaw',
      );
      await resumed;
      expect(kernel(owned, 'cgroup.freeze'), '0');
      expect((await response.future)['stdout'], 'graph-live');
      await owned.close();
      expect(owned.supported, false);
    },
    skip: !available,
  );

  test(
    'dead guardian revokes refund and exact receipt repair joins sibling unit',
    () async {
      final owned = await owner();
      addTearDown(owned.close);
      final errors = <Object>[];
      final entered = Completer<void>();
      final messages = owned.messages.listen(
        (value) {
          if (value['type'] == 'tool_rpc' && !entered.isCompleted) {
            entered.complete();
          }
        },
        onError: (Object error) {
          errors.add(error);
        },
      );
      addTearDown(messages.cancel);
      owned.send({
        'id': 1,
        'inputs': [],
        'chromium': chromium,
        'rpc': true,
        'code': '''
const popup = window.open('about:blank');
if (!popup) throw new Error('actual popup missing');
const worker = new Worker(URL.createObjectURL(new Blob(['setInterval(()=>postMessage(1),10)'], {type:'text/javascript'})));
await tools.read_file({path:'/chat/held-owner-death'});
worker.terminate(); popup.close();
''',
      });
      await entered.future;
      await _until(() => (owned.receipt!['liveBirths'] as List).length > 2);
      await pauseWithOwnedDiagnostic(owned);
      expect(owned.isPaused, true);
      final retainedBirths = List<Map<String, dynamic>>.from(
        owned.receipt!['liveBirths'] as List,
      );
      final wrapper = {
        'pid': owned.receipt!['wrapperPid'],
        'birth': owned.receipt!['wrapperBirth'],
      };
      expect(retainedBirths.length, greaterThan(2));
      expect(retainedBirths.length, lessThanOrEqualTo(128));
      Process.killPid(
        owned.receipt!['guardianPid'] as int,
        ProcessSignal.sigkill,
      );
      await _until(() => !owned.isPaused);
      expect(owned.isPaused, false);
      try {
        await owned.close();
      } on CodeSandboxOwnershipException catch (error, stack) {
        stdout.writeln(
          jsonEncode({
            'proof': 'code-owner-repair-refusal',
            'unit': owned.receipt?['unit'],
            'stage': error.stage?.name,
            'reason': error.reason?.name,
          }),
        );
        Error.throwWithStackTrace(error, stack);
      }
      expect(errors, isNotEmpty);
      expect(errors, hasLength(1));
      expect(errors.single, isA<CodeSandboxOwnershipException>());
      for (final birth in [...retainedBirths, wrapper]) {
        final stat = File('/proc/${birth['pid']}/stat');
        final currentBirth = stat.existsSync()
            ? stat.readAsStringSync().split(')').last.trim().split(' ')[19]
            : null;
        expect(
          currentBirth,
          isNot(birth['birth']),
          reason: 'Actual retained descendant/wrapper birth must retire',
        );
      }
      await _until(
        () => !Directory(owned.receipt!['cgroup'] as String).existsSync(),
      );
    },
    skip: !available,
  );

  Future<void> bridgeCase({
    required bool waiting,
    required bool workingParallel,
    bool immediateApproval = false,
    bool immediateReply = false,
  }) async {
    final now = DateTime.utc(2026, 10, 2);
    final session = AgentSessionRecord(
      id: 1,
      sessionUuid: 'fixture',
      kind: AgentSessionKind.chat,
      compressionCount: 0,
      counters: const SessionNudgeCounters(),
      todos: const [],
      state: const {},
      createdAt: now,
      updatedAt: now,
    );
    final token = AgentRunCancellationToken(runId: 1, syncId: 'fixture');
    final sandbox = _ObservedSandbox(paths(), onOwnerReady: captureReady);
    final entered = Completer<void>(),
        workEntered = Completer<void>(),
        release = Completer<void>();
    AgentRunCancellationToken? cellToken;
    final gateway = _Gateway((request) async {
      cellToken = request.turn.token;
      final isWork = request.arguments['path'] == '/chat/work';
      if (isWork) {
        workEntered.complete();
        await release.future;
      } else {
        if (immediateApproval) {
          request.permissionWaitObserver?.call(true);
          try {
            await Future<void>.value();
          } finally {
            request.permissionWaitObserver?.call(false);
          }
        }
        if (waiting) request.permissionWaitObserver?.call(true);
        entered.complete();
        try {
          if (!immediateReply) {
            await release.future;
          }
        } finally {
          if (waiting) request.permissionWaitObserver?.call(false);
        }
      }
      return _ok(request);
    });
    final dispatcher = RuntimeToolDispatcherImpl(
      registry: _Registry(),
      gateway: gateway,
      store: _Store(session),
      files: _Files(),
    );
    final bridge = CodeRpcBridgeImpl(
      sandbox,
      dispatcher,
      loadStdlib: () async => '',
    );
    final run = bridge.run(
      turn: _Turn(_surface(), token, session),
      executeCodeCallId: 'execute',
      wallClock: const Duration(seconds: 1),
      code: workingParallel
          ? "await Promise.all([tools.read_file({path:'/chat/work'}),tools.read_file({path:'/chat/wait'})]);print('done');"
          : "await tools.read_file({path:'/chat/wait'});print('done');",
    );
    var returned = false;
    unawaited(
      run.then<void>(
        (_) {
          returned = true;
        },
        onError: (Object error, StackTrace stack) {
          returned = true; // The original run is joined/rethrown below.
        },
      ),
    );
    addTearDown(() async {
      if (!release.isCompleted) release.complete();
      token.cancel();
      await run;
    });
    Object? earlyFailure;
    StackTrace? earlyStack;
    final firstStage = await Future.any<String>([
      entered.future.then((_) => 'executor'),
      run.then(
        (_) => 'terminal',
        onError: (Object error, StackTrace stack) {
          earlyFailure = error;
          earlyStack = stack;
          return 'fault';
        },
      ),
    ]);
    final failed = earlyFailure;
    if (failed != null) {
      Error.throwWithStackTrace(failed, earlyStack!);
    }
    expect(
      firstStage,
      'executor',
      reason: 'Actual run settled before held gateway admission.',
    );
    if (workingParallel) await workEntered.future;
    final control = await sandbox.control.future;
    final observed = await sandbox.observedControl.future;
    if (immediateReply) {
      final result = await run;
      expect(result.stdout, 'done');
      expect(result.error, isNull);
      expect(result.timedOut, false);
      expect(result.cancelled, false);
      expect(token.isCancelled, false);
      expect(observed.pauseCalls, 0);
      expect(
        observed.resumeCalls,
        0,
        reason: 'Idle target receives no native resume dispatch.',
      );
      return;
    }
    if (waiting && !workingParallel) {
      await _until(() => sandbox.refundObserved.isCompleted);
    }
    await sandbox.clock.advance(const Duration(seconds: 2));
    if (!(waiting && !workingParallel)) {
      await _until(() => cellToken?.isCancelled == true);
    }
    expect(
      returned,
      false,
      reason: 'the actual held gateway still owns its effect',
    );
    if (waiting && !workingParallel) {
      expect(token.isCancelled, false);
      expect(control.isPaused, true);
    } else {
      expect(token.isCancelled, false);
      expect(cellToken?.isCancelled, true);
      expect(control.isPaused, false);
    }
    release.complete();
    final result = await run;
    expect(result.timedOut, !(waiting && !workingParallel));
    expect(token.isCancelled, false);
    if (!result.timedOut) {
      expect(result.stdout, 'done');
      expect(result.error, isNull);
      expect(result.cancelled, false);
      expect(
        token.isCancelled,
        false,
        reason: 'Proved ordinary cleanup must not cancel successful code.',
      );
      expect(observed.pauseCalls, 1);
      expect(
        observed.resumeCalls,
        1,
        reason: 'Observer settlement and RPC completion share one real thaw.',
      );
    }
  }

  test(
    'real bridge and dispatcher refund only actual eligible user wait',
    () => bridgeCase(waiting: true, workingParallel: false),
    skip: !available,
  );
  test(
    'unknown preview without user wait completes with no idle native control dispatch',
    () => bridgeCase(
      waiting: false,
      workingParallel: false,
      immediateReply: true,
    ),
    skip: !available,
  );
  test(
    'one working RPC prevents refund while another user approval is held',
    () => bridgeCase(waiting: true, workingParallel: true),
    skip: !available,
  );
  test(
    'immediate approval returns to actual executor budget and joins its effect',
    () => bridgeCase(
      waiting: false,
      workingParallel: false,
      immediateApproval: true,
    ),
    skip: !available,
  );
  test(
    'unknown preview with held executor consumes work budget and joins',
    () => bridgeCase(waiting: false, workingParallel: false),
    skip: !available,
  );
}
