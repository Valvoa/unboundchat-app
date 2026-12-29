// SPDX-License-Identifier: MIT
part of 'code_rpc_bridge_test.dart';

void codeCellTimeoutTests() {
  for (final value in <Object?>[null, -1, 5, 45, 60.0, 120, 300, 999]) {
    test('execute_code forwards clamped timeout_seconds $value', () async {
      final token = AgentRunCancellationToken(runId: 1, syncId: 'cell');
      final turn = _Turn(ToolSurface.empty, token);
      final contexts = InMemoryRuntimeRunContextRegistry()..bind(1, turn);
      int? limit;
      final bridge = CodeRpcBridgeImpl(
        _Sandbox((request, _) async {
          limit = request.timeoutMs;
          return _ok('4');
        }),
        _Dispatcher((_, _) => {}),
        loadStdlib: () async => '',
      );
      final ctx = ToolInvocationContext(
        toolCallId: 'cell',
        toolName: 'execute_code',
        arguments: {'code': 'console.log(2+2)', 'timeout_seconds': ?value},
        rawArguments: '{}',
        turn: turn,
        kernel: _ExecuteKernel(contexts, bridge),
        state: _State(),
      );
      if (value is double) {
        expect(
          const ExecuteCodeToolAdapter()
              .preview(ctx)
              .single
              .arguments['timeout_seconds'],
          isA<int>(),
        );
      }
      await const ExecuteCodeToolAdapter().execute(ctx);
      expect(
        limit,
        (value == null ? 30 : (value as num).toInt().clamp(5, 300)) * 1000,
      );
    });
  }

  test('run cancellation inside RPC stops the parent turn', () async {
    final parent = AgentRunCancellationToken(runId: 1, syncId: 'cell');
    final bridge = CodeRpcBridgeImpl(
      _Sandbox((request, handler) async {
        await handler('read_file', {});
        return _ok('done');
      }),
      _CancellingDispatcher(),
      loadStdlib: () async => '',
    );
    await bridge.run(
      turn: _Turn(_surface(['read_file']), parent),
      executeCodeCallId: 'cell',
      code: 'await tools.read_file({})',
    );
    expect(parent.isCancelled, true);
  });

  test(
    'pure loop timeout has no external effect and has display flag',
    () async {
      final parent = AgentRunCancellationToken(runId: 1, syncId: 'cell');
      final ctx = ToolInvocationContext(
        toolCallId: 'cell',
        toolName: 'execute_code',
        arguments: const {'code': 'while(true){}'},
        rawArguments: '{}',
        turn: _Turn(ToolSurface.empty, parent),
        kernel: _Kernel(),
        state: _State(),
      );
      final result = await const ExecuteCodeToolAdapter().completeAfterRestart(
        ctx,
        pausedInvocationIndex: 0,
        pausedResult: KernelInvocationResult(
          kernelName: 'v2_execute_code',
          result: AgentCapabilityResult.ok({
            'tool_calls_made': 0,
            'error_type': 'timed_out',
            'error': {'name': 'TimeoutError', 'message': 'Code ran too long.'},
            'rpcCalls': <Map<String, Object?>>[],
          }),
          purity: AgentCapabilityPurity.sideEffecting,
          dispatched: true,
        ),
        earlierInvocationResults: const [],
      );
      expect(result.outcome, SessionToolOutcome.unknown);
      expect(result.effect, SessionEffect.none);
      expect(result.display['codeTimedOut'], true);
    },
  );

  test(
    'expired permission wait restores parent background lease before continuing',
    () async {
      var acquisitions = 0;
      final oldLease = _CellTestLease(), newLease = _CellTestLease();
      final parent = AgentRunCancellationToken(
        runId: 1,
        syncId: 'cell',
        backgroundLease: oldLease,
        acquireBackgroundLease: () async {
          acquisitions++;
          return newLease;
        },
      );
      final dispatcher = _BackgroundWaitDispatcher();
      final bridge = CodeRpcBridgeImpl(
        _Sandbox((request, handler) async {
          await handler('read_file', {'path': '/chat/a'});
          request.onWorkTimeout?.call();
          return CodeRunResult.timedOut(request.timeoutMs);
        }),
        dispatcher,
        loadStdlib: () async => '',
      );
      final result = await bridge.run(
        turn: _Turn(_surface(['read_file']), parent),
        executeCodeCallId: 'cell',
        code: 'await tools.read_file({})',
      );
      expect(result.timedOut, true);
      expect(parent.isCancelled, false);
      expect(oldLease.released, true);
      expect(newLease.released, false);
      expect(parent.backgroundLease, same(newLease));
      expect(acquisitions, 1);
    },
  );

  for (final timeout in [true, false]) {
    test(
      '${timeout ? 'timeout' : 'finished cell'} closes RPC and joins effects without stopping turn',
      () async {
        final parent = AgentRunCancellationToken(runId: 1, syncId: 'cell');
        final dispatcher = _HeldDispatcher();
        final handle = _HeldCellHandle(finishEarly: !timeout);
        final bridge = CodeRpcBridgeImpl(
          WebViewCodeSandbox(factory: () => handle),
          dispatcher,
          loadStdlib: () async => '',
        );
        var returned = false;
        final running = bridge
            .run(
              turn: _Turn(_surface(['write_file']), parent),
              executeCodeCallId: 'cell',
              code: 'void tools.write_file({})',
              wallClock: const Duration(seconds: 1),
            )
            .then((value) {
              returned = true;
              return value;
            });
        try {
          await dispatcher.entered.future;
          if (timeout) await dispatcher.cell!.cancelled;
          await handle.stopped.future;
          expect(parent.isCancelled, false);
          expect(dispatcher.cell!.isCancelled, timeout);
          expect(returned, false);
          expect(handle.disposed, false);
          final late = await handle.handler!('write_file', {
            'path': '/chat/late',
          });
          expect(late, contains('error'));
          expect(dispatcher.calls, 1);
          dispatcher.release.complete();
          final result = await running;
          expect(result.timedOut, timeout);
          if (timeout) {
            expect(result.toToolData()['error_type'], 'timed_out');
            expect(
              result.error?['message'],
              'Code stopped because it ran longer than 1 seconds.',
            );
          }
          expect(result.cancelled, false);
          expect(parent.isCancelled, false);
          expect(dispatcher.settled, true);
          expect(dispatcher.writes, timeout ? 0 : 1);
          expect(handle.disposed, true);
        } finally {
          if (!dispatcher.release.isCompleted) dispatcher.release.complete();
          await running;
        }
      },
    );
  }

  test(
    'default production execute_code deadline kills endless JS; fresh cell returns 4',
    () async {
      final token = AgentRunCancellationToken(runId: 1, syncId: 'cell');
      final turn = _Turn(ToolSurface.empty, token);
      final contexts = InMemoryRuntimeRunContextRegistry()..bind(1, turn);
      final sandbox = _ShortWorkerSandbox();
      final bridge = CodeRpcBridgeImpl(
        sandbox,
        _Dispatcher((_, _) => {}),
        loadStdlib: () async => '',
      );
      final executor = RuntimeExecuteCodeExecutor(contexts, bridge);
      Future<AgentCapabilityResult> run(String code) => executor.execute(
        AgentCapabilityCall(
          run: turn.run,
          name: 'v2_execute_code',
          arguments: {'code': code},
          executionScope: null,
        ),
      );
      final result = await run('while(true){}');
      expect(sandbox.limit, 30000);
      expect(result.data['error_type'], 'timed_out');
      expect(token.isCancelled, false);
      expect(sandbox.handles.single.disposed, true);
      // Recovery tests cell isolation, not how the host schedules a second
      // Node startup. Keep its work clock at zero until its result is joined.
      sandbox.recovery = true;
      expect((await run('console.log(2+2)')).data['stdout'], '4');
      expect(sandbox.handles, hasLength(2));
      expect(sandbox.handles.every((h) => h.disposed), true);
    },
  );

  test(
    'user Stop still closes a running production cell and the turn',
    () async {
      final token = AgentRunCancellationToken(runId: 1, syncId: 'cell');
      final sandbox = _ShortWorkerSandbox();
      final bridge = CodeRpcBridgeImpl(
        sandbox,
        _Dispatcher((_, _) => {}),
        loadStdlib: () async => '',
      );
      final running = bridge.run(
        turn: _Turn(ToolSurface.empty, token),
        executeCodeCallId: 'cell',
        code: 'while(true){}',
      );
      await sandbox.started.future;
      token.cancel();
      final result = await running;
      expect(token.isCancelled, true);
      expect(result.cancelled, true);
      expect(result.timedOut, false);
      expect(sandbox.handles.single.disposed, true);
    },
  );
}

class _ExecuteKernel extends Fake implements KernelInvoker {
  _ExecuteKernel(this.contexts, this.bridge);
  final RuntimeRunContextRegistry contexts;
  final CodeRpcBridge bridge;
  @override
  Future<KernelInvocationResult> call(
    String name,
    Map<String, Object?> args,
  ) async => KernelInvocationResult(
    kernelName: name,
    result: await RuntimeExecuteCodeExecutor(contexts, bridge).execute(
      AgentCapabilityCall(
        run: contexts.lookup(1)!.run,
        name: name,
        arguments: Map<String, dynamic>.from(args),
        executionScope: null,
      ),
    ),
    purity: AgentCapabilityPurity.sideEffecting,
    dispatched: true,
  );
}

class _HeldDispatcher extends Fake implements RuntimeToolDispatcher {
  final entered = Completer<void>();
  final release = Completer<void>();
  AgentRunCancellationToken? cell;
  int calls = 0, writes = 0;
  bool settled = false;
  @override
  Future<ToolExecutionOutcome> dispatch(
    RuntimeTurnScope turn, {
    required String toolCallId,
    required String toolName,
    required Map<String, Object?> arguments,
  }) async {
    cell = turn.token;
    calls++;
    entered.complete();
    await release.future;
    if (!turn.token.isCancelled) writes++;
    settled = true;
    return const ToolExecutionOutcome(
      content: '{"outcome":"unknown"}',
      outcome: SessionToolOutcome.unknown,
      effect: SessionEffect.unknown,
    );
  }
}

/// Shortens only the physical test clock, while pinning the production limit.
class _ShortWorkerSandbox implements AgentCodeRpcSandbox {
  final handles = <_NodeCellHandle>[];
  final started = Completer<void>();
  int? limit;
  bool recovery = false;
  @override
  Future<CodeRunResult> run(CodeRunRequest request) =>
      throw UnimplementedError();
  @override
  Future<CodeRunResult> runWithRpc(
    CodeRunRequest request,
    CodeRpcHandler handler, {
    required bool Function() clockPaused,
  }) {
    limit = request.timeoutMs;
    final clock = Stopwatch();
    final handle = _NodeCellHandle(() {
      clock.start();
      if (!started.isCompleted) started.complete();
    });
    handles.add(handle);
    return WebViewCodeSandbox(
      factory: () => handle,
      rpcElapsedTime: () => recovery ? Duration.zero : clock.elapsed,
    ).runWithRpc(
      CodeRunRequest(
        code: request.code,
        rpc: true,
        timeoutMs: 1000,
        cancellationSignal: request.cancellationSignal,
        onWorkTimeout: request.onWorkTimeout,
        onAdmissionClosed: request.onAdmissionClosed,
      ),
      handler,
      clockPaused: clockPaused,
    );
  }
}

/// Runs the real guest JS body on Node; the Dart WebView owner owns its lifetime.
class _NodeCellHandle
    implements CodeRpcWebViewHandle, CodeStoppingWebViewHandle {
  _NodeCellHandle(this.onStart);
  final void Function() onStart;
  Process? process;
  Future<int>? exit;
  bool disposed = false, stopped = false;
  @override
  Future<Map<String, dynamic>> run(CodeRunRequest request) =>
      runWithRpc(request, (_, _) async => {});
  @override
  Future<Map<String, dynamic>> runWithRpc(
    CodeRunRequest request,
    CodeRpcHandler handler,
  ) async {
    process = await Process.start('node', [
      '-e',
      'const args=JSON.parse(process.argv[1]); '
          'process.stdout.write("ready\\n"); '
          'const AsyncFunction=Object.getPrototypeOf(async function(){}).constructor; '
          'new AsyncFunction("code","inputs","rpcEnabled","stdlibSource","pdfSource","pdfWorkerSource","xlsxSource",args.body)'
          '(...args.values).then(x=>process.stdout.write(JSON.stringify(x)));',
      jsonEncode({
        'body': codeSandboxFunctionBody,
        'values': [request.code, [], true, '', '', '', ''],
      }),
    ]);
    exit = process!.exitCode;
    if (stopped) process!.kill();
    final output = StringBuffer();
    await for (final line
        in process!.stdout
            .transform(utf8.decoder)
            .transform(const LineSplitter())) {
      if (line == 'ready') {
        onStart();
      } else {
        output.write(line);
      }
    }
    final status = await exit;
    if (status != 0) throw StateError('Cell process stopped: $status');
    return jsonDecode(output.toString()) as Map<String, dynamic>;
  }

  @override
  void stopExecution() {
    stopped = true;
    process?.kill();
  }

  @override
  Future<void> dispose() async {
    stopExecution();
    await exit;
    disposed = true;
  }
}

class _HeldCellHandle
    implements CodeRpcWebViewHandle, CodeStoppingWebViewHandle {
  _HeldCellHandle({required this.finishEarly});
  final bool finishEarly;
  final stopped = Completer<void>();
  final reply = Completer<Map<String, dynamic>>();
  CodeRpcHandler? handler;
  bool disposed = false;
  @override
  Future<Map<String, dynamic>> run(CodeRunRequest request) =>
      throw UnimplementedError();
  @override
  Future<Map<String, dynamic>> runWithRpc(
    CodeRunRequest request,
    CodeRpcHandler rpc,
  ) {
    handler = rpc;
    unawaited(rpc('write_file', {'path': '/chat/a'}).then((_) {}));
    if (finishEarly) reply.complete({'ok': true, 'elapsed_ms': 1});
    return reply.future;
  }

  @override
  void stopExecution() {
    if (!stopped.isCompleted) stopped.complete();
    if (!reply.isCompleted) reply.complete({'ok': false, 'elapsed_ms': 1});
  }

  @override
  Future<void> dispose() async {
    disposed = true;
  }
}

class _CellTestLease extends Fake implements BackgroundStreamingLease {
  bool released = false;
  @override
  Future<void> release({
    bool showCompletionNotification = false,
    String? conversationTitle,
    bool wasSuccessful = true,
    int? conversationId,
    int? messageId,
  }) async {
    released = true;
  }
}

class _BackgroundWaitDispatcher extends Fake implements RuntimeToolDispatcher {
  @override
  Future<ToolExecutionOutcome> dispatch(
    RuntimeTurnScope turn, {
    required String toolCallId,
    required String toolName,
    required Map<String, Object?> arguments,
  }) async {
    await turn.token.releaseBackgroundLease();
    return const ToolExecutionOutcome(
      content: '{}',
      outcome: SessionToolOutcome.ok,
      effect: SessionEffect.none,
    );
  }
}

class _CancellingDispatcher extends Fake implements RuntimeToolDispatcher {
  @override
  Future<ToolExecutionOutcome> dispatch(
    RuntimeTurnScope turn, {
    required String toolCallId,
    required String toolName,
    required Map<String, Object?> arguments,
  }) async {
    turn.token.cancel();
    return const ToolExecutionOutcome(
      content: '{"cancelled":true}',
      outcome: SessionToolOutcome.cancelled,
      effect: SessionEffect.none,
    );
  }
}
