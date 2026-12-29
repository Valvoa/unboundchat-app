// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:unboundchat/services/agent/code/agent_code_sandbox.dart';
import 'package:unboundchat/services/agent/code/webview_code_sandbox.dart';
import '../../../../helpers/service_failure_logs.dart';

class _FakeEngine implements AgentCodeSandbox {
  final pending = <Completer<CodeRunResult>>[];
  var active = 0;
  var maximum = 0;
  @override
  Future<CodeRunResult> run(CodeRunRequest request) async {
    active++;
    if (active > maximum) maximum = active;
    final reply = Completer<CodeRunResult>();
    pending.add(reply);
    final result = await reply.future;
    active--;
    return result;
  }
}

class _FakeView implements CodeWebViewHandle {
  _FakeView(this.work);
  final Future<Map<String, dynamic>> Function() work;
  var disposed = false;
  @override
  Future<Map<String, dynamic>> run(CodeRunRequest request) => work();
  @override
  Future<void> dispose() async => disposed = true;
}

class _HeldRpcView implements CodeRpcWebViewHandle {
  final work = Completer<Map<String, dynamic>>();
  final disposing = Completer<void>();
  final disposed = Completer<void>();
  @override
  Future<Map<String, dynamic>> run(CodeRunRequest request) => work.future;
  @override
  Future<Map<String, dynamic>> runWithRpc(
    CodeRunRequest request,
    CodeRpcHandler handler,
  ) => work.future;
  @override
  Future<void> dispose() async {
    disposing.complete();
    await disposed.future;
  }
}

class _InvokingRpcView implements CodeRpcWebViewHandle {
  final ready = Completer<void>();
  final work = Completer<Map<String, dynamic>>();
  final disposing = Completer<void>();
  final disposed = Completer<void>();
  final disposeJoined = Completer<void>();
  late CodeRpcHandler callback;

  Future<Map<String, Object?>> dispatch() => callback('read_file', const {});

  @override
  Future<Map<String, dynamic>> run(CodeRunRequest request) => work.future;

  @override
  Future<Map<String, dynamic>> runWithRpc(
    CodeRunRequest request,
    CodeRpcHandler handler,
  ) {
    callback = handler;
    ready.complete();
    return work.future;
  }

  @override
  Future<void> dispose() async {
    disposing.complete();
    try {
      await disposed.future;
    } finally {
      disposeJoined.complete();
    }
  }
}

class _StoppingRpcView extends _InvokingRpcView
    implements CodeStoppingWebViewHandle {
  @override
  void stopExecution() {}
}

Future<void> _until(bool Function() condition) async {
  final stop = Stopwatch()..start();
  while (!condition()) {
    if (stop.elapsed > const Duration(seconds: 10)) {
      throw TimeoutException('Expected fixture phase was not reached.');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

const _ok = CodeRunResult(
  ok: true,
  result: 1,
  console: [],
  outputFiles: [],
  elapsedMs: 1,
  timedOut: false,
);

void main() {
  test('native approval wait longer than budget keeps cell alive', () async {
    final view = _HeldRpcView();
    var paused = true, returned = false;
    var elapsed = Duration.zero;
    var reads = 0;
    final pending =
        WebViewCodeSandbox(
              factory: () => view,
              rpcElapsedTime: () {
                reads++;
                return elapsed;
              },
            )
            .runWithRpc(
              CodeRunRequest(
                code: 'await tools.read_file({})',
                rpc: true,
                timeoutMs: 1000,
              ),
              (_, args) async => const {},
              clockPaused: () => paused,
            )
            .then((result) {
              returned = true;
              return result;
            });
    addTearDown(() async {
      paused = false;
      if (!view.work.isCompleted) view.work.complete({'ok': true});
      if (!view.disposed.isCompleted) view.disposed.complete();
      await pending;
    });
    await _until(() => reads > 0);
    elapsed = const Duration(milliseconds: 1400);
    final before = reads;
    await _until(() => reads > before);
    expect(returned, false);
    expect(view.disposing.isCompleted, false);
    paused = false;
    view.work.complete({'ok': true});
    await Future.any<Object?>([view.disposing.future, pending]);
    expect(
      view.disposing.isCompleted,
      true,
      reason: 'The view must start closing before the run returns.',
    );
    await view.disposing.future;
    view.disposed.complete();
    expect((await pending).timedOut, false);
  });

  test(
    'Stop joins WebView disposal and observes late execution failure',
    () async {
      final view = _HeldRpcView();
      final cancelled = Completer<void>();
      final pending = WebViewCodeSandbox(factory: () => view).runWithRpc(
        CodeRunRequest(
          code: 'await tools.read_file({path:"/chat/held"});',
          rpc: true,
          cancellationSignal: cancelled.future,
        ),
        (_, args) async => const {},
        clockPaused: () => true,
      );
      var returned = false;
      unawaited(
        pending.then((_) {
          returned = true;
        }),
      );
      cancelled.complete();
      await view.disposing.future;
      expect(returned, false);
      view.disposed.complete();
      expect((await pending).cancelled, true);
      view.work.completeError(StateError('synthetic late view failure'));
      await Future<void>.delayed(Duration.zero);

      await Future<void>.delayed(Duration.zero);
    },
  );

  Future<void> joinedRpcCase({
    bool timeout = false,
    bool normalReply = false,
    bool disposalFailure = false,
    bool rpcFailure = false,
    bool stopping = true,
  }) async {
    final view = stopping ? _StoppingRpcView() : _InvokingRpcView();
    final entered = Completer<void>();
    final effect = Completer<Map<String, Object?>>();
    final cancelled = Completer<void>();
    final expired = Completer<void>();
    final cleanupDebt = StateError('controlled native cleanup debt');
    final effectDebt = StateError('controlled admitted effect failure');
    var calls = 0;
    var returned = false;
    final run = WebViewCodeSandbox(factory: () => view).runWithRpc(
      CodeRunRequest(
        code: 'await tools.read_file({path:"/chat/held"});',
        rpc: true,
        timeoutMs: 1000,
        cancellationSignal: cancelled.future,
        onWorkTimeout: expired.complete,
      ),
      (_, args) {
        calls++;
        entered.complete();
        return effect.future;
      },
      clockPaused: () => false,
    );
    final outcome = run.then<Object>(
      (result) {
        returned = true;
        return result;
      },
      onError: (Object error, StackTrace stack) {
        returned = true;
        return error;
      },
    );
    Future<Object>? admitted;
    addTearDown(() async {
      if (!cancelled.isCompleted) cancelled.complete();
      if (!view.disposed.isCompleted) view.disposed.complete();
      if (!effect.isCompleted) effect.complete({'content': 'late'});
      await admitted;
      await outcome;
      if (!view.work.isCompleted) view.work.complete({'ok': true});
    });
    await view.ready.future;
    admitted = view.dispatch().then<Object>(
      (value) => value,
      onError: (Object error, StackTrace stack) => error,
    );
    await entered.future;
    if (normalReply) {
      view.work.complete({'ok': true, 'result': 42});
    } else if (timeout) {
      await expired.future;
    } else {
      cancelled.complete();
    }
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(
      view.disposing.isCompleted,
      !stopping,
      reason: 'The admitted effect must settle before native disposal.',
    );
    expect(returned, false);
    expect((await view.dispatch())['error'], isNotNull);
    expect(calls, 1, reason: 'Retired owner cannot admit a late handler.');
    if (rpcFailure) {
      effect.completeError(effectDebt);
    } else {
      effect.complete({'content': 'late'});
    }
    await view.disposing.future;
    expect(returned, false, reason: 'Native disposal is still held.');
    if (disposalFailure) {
      view.disposed.completeError(cleanupDebt);
    } else {
      view.disposed.complete();
    }
    await view.disposeJoined.future;
    final actualEffect = await admitted;
    final actual = await outcome;
    if (disposalFailure) {
      expect(
        actual,
        isA<CodeNativeCleanupDebt>().having(
          (debt) => debt.owner,
          'identical original native owner',
          same(view),
        ),
      );
      final debt = actual as CodeNativeCleanupDebt;
      await expectLater(debt.actualRetirement, throwsA(same(cleanupDebt)));
    } else if (rpcFailure) {
      expect(actualEffect, same(effectDebt));
      expect(actual, same(effectDebt));
    } else {
      final result = actual as CodeRunResult;
      expect(result.timedOut, timeout);
      expect(result.cancelled, !timeout && !normalReply);
      if (normalReply) expect(result.result, 42);
    }
    expect((await view.dispatch())['error'], isNotNull);
    expect(calls, 1);
  }

  test(
    'non-stopping owner disposes before admitted effect settles',
    () => joinedRpcCase(stopping: false),
  );

  test(
    'Stop joins admitted WebView RPC and native disposal before terminal',
    () => joinedRpcCase(),
  );
  test(
    'unsupported approval hint still expires then joins real WebView RPC',
    () => joinedRpcCase(timeout: true),
  );
  test(
    'normal WebView reply joins its outstanding admitted RPC',
    () => joinedRpcCase(normalReply: true),
  );
  test(
    'WebView disposal debt remains visible after admitted RPC joins',
    () async {
      final failureLogs = captureServiceFailureLogs();
      await joinedRpcCase(disposalFailure: true);
      expectServiceFailureLog(
        failureLogs,
        event: 'agent.code_observation.degraded',
        source: 'webview_code_sandbox',
      );
    },
  );
  test(
    'late admitted WebView RPC failure remains visible after Stop',
    () => joinedRpcCase(rpcFailure: true),
  );

  test(
    'Stop keeps the view alive until the admitted tool effect settles',
    () async {
      final view = _StoppingRpcView();
      final effect = Completer<Map<String, Object?>>();
      final cancel = Completer<void>();
      final running = WebViewCodeSandbox(factory: () => view).runWithRpc(
        CodeRunRequest(
          code: 'await tools.read_file({});',
          rpc: true,
          cancellationSignal: cancel.future,
        ),
        (_, _) => effect.future,
        clockPaused: () => false,
      );
      await view.ready.future;
      final admitted = view.dispatch();
      cancel.complete();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      final disposedEarly = view.disposing.isCompleted;
      effect.complete({'ok': true});
      await admitted;
      await view.disposing.future;
      view.disposed.complete();
      expect((await running).cancelled, true);
      view.work.complete({'ok': true});
      expect(disposedEarly, false);
    },
  );

  test('request bounds and basename cleaning', () {
    expect(() => CodeRunRequest(code: ''), throwsArgumentError);
    expect(
      () => CodeRunRequest(code: 'x', timeoutMs: 999),
      throwsArgumentError,
    );
    expect(
      () => CodeRunRequest(code: 'x', timeoutMs: 60001),
      throwsArgumentError,
    );
    expect(
      () => CodeRunRequest(
        code: 'x',
        inputs: [
          CodeInputFile(
            name: 'x',
            mimeType: 'text/plain',
            data: Uint8List(codeMaxInputBytes + 1),
          ),
        ],
      ),
      throwsArgumentError,
    );
    expect(safeCodeFileName('../chart.svg'), 'chart.svg');
    expect(() => safeCodeFileName('..'), throwsArgumentError);
  });

  test('reply maps files and clips result, console, and errors', () {
    final reply = CodeRunResult.fromPayload({
      'ok': false,
      'result': 'x' * 40000,
      'console': [
        {'level': 'log', 'text': 'y' * 40000},
      ],
      'output_files': [
        {
          'name': '../data.bin',
          'mime_type': 'application/octet-stream',
          'base64': base64Encode([0, 255]),
          'is_text': false,
        },
      ],
      'error': {'name': 'Error', 'message': 'z' * 700},
      'elapsed_ms': 5,
      'timed_out': false,
    });
    expect(reply.result, contains('truncated'));
    expect(reply.console.single['text'], contains('truncated'));
    expect(reply.error!['message'].toString().length, 600);
    expect(reply.outputFiles.single.name, 'data.bin');
    expect(reply.outputFiles.single.data, [0, 255]);
  });

  test('global limit is two and queued cancellation exits', () async {
    final engine = _FakeEngine();
    final gate = LimitedCodeSandbox(engine);
    final first = gate.run(CodeRunRequest(code: 'return 1'));
    final second = gate.run(CodeRunRequest(code: 'return 2'));
    final cancelled = Completer<void>();
    final third = gate.run(
      CodeRunRequest(code: 'return 3', cancellationSignal: cancelled.future),
    );
    await Future<void>.delayed(Duration.zero);
    expect(engine.maximum, 2);
    cancelled.complete();
    expect((await third).cancelled, true);
    engine.pending[0].complete(_ok);
    engine.pending[1].complete(_ok);
    await Future.wait([first, second]);
    expect(engine.pending.length, 2);
  });

  test('WebView policy blocks navigation and all resources', () {
    expect(blockCodeNavigation(), NavigationActionPolicy.CANCEL);
    expect(blockCodeRequest().statusCode, 403);
    expect(codeSandboxCsp, contains("default-src 'none'"));
  });

  test('only the exact main-frame bootstrap data request may load', () {
    final initial = Uri.dataFromString(
      codeSandboxHtml,
      mimeType: 'text/html',
      encoding: utf8,
      base64: true,
    );
    final allowed = codeBootstrapResponse(
      initial,
      document: codeSandboxHtml,
      isMainFrame: true,
    );
    expect(allowed.statusCode, 200);
    expect(utf8.decode(allowed.data!), codeSandboxHtml);
    for (final uri in [
      Uri.parse('https://example.com/'),
      Uri.parse('file:///private'),
      Uri.parse('about:blank'),
      Uri.dataFromString('<script>untrusted()</script>', mimeType: 'text/html'),
      Uri.dataFromString(codeSandboxHtml, mimeType: 'text/plain'),
    ]) {
      expect(
        codeBootstrapResponse(
          uri,
          document: codeSandboxHtml,
          isMainFrame: true,
        ).statusCode,
        403,
      );
    }
    expect(
      codeBootstrapResponse(
        initial,
        document: codeSandboxHtml,
        isMainFrame: false,
      ).statusCode,
      403,
    );
  });

  test('Android empty startup locator receives only the app-owned page', () {
    final placeholder = Uri.parse('data:text/html; charset=utf-8;base64,');
    final response = codeBootstrapResponse(
      placeholder,
      document: codeSandboxHtml,
      isMainFrame: true,
    );
    expect(response.statusCode, 200);
    expect(utf8.decode(response.data!), codeSandboxHtml);
    expect(
      codeBootstrapResponse(
        placeholder,
        document: codeSandboxHtml,
        isMainFrame: false,
      ).statusCode,
      403,
    );
  });

  test('WebView reply is parsed and handle is disposed', () async {
    late _FakeView view;
    final sandbox = WebViewCodeSandbox(
      factory: () => view = _FakeView(
        () async => {
          'ok': true,
          'result': 4,
          'console': [],
          'output_files': [],
          'elapsed_ms': 4,
          'timed_out': false,
        },
      ),
    );
    final result = await sandbox.run(CodeRunRequest(code: 'return 4'));
    expect(result.result, 4);
    expect(view.disposed, true);
  });

  test('WebView timeout disposes an unresponsive handle', () async {
    late _FakeView view;
    final sandbox = WebViewCodeSandbox(
      factory: () =>
          view = _FakeView(() => Completer<Map<String, dynamic>>().future),
    );
    final result = await sandbox.run(
      CodeRunRequest(code: 'while(true){}', timeoutMs: 1000),
    );
    expect(result.timedOut, true);
    expect(view.disposed, true);
  });
}
