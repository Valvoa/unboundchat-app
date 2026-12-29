// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/agent/runtime/contracts/turn_analytics.dart';
import 'dart:async';

import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart'
    show MethodChannel, MethodCall, PlatformException;
import 'package:unboundchat/services/agent/code/webview_code_worker.dart';
import 'package:unboundchat/services/agent/code/agent_code_sandbox.dart';
import 'package:unboundchat/services/agent/code/webview_code_sandbox.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';

import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/agent/runtime/code/code_rpc_bridge.dart';
import 'package:unboundchat/services/agent/runtime/contracts/capability_gateway.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';

class _Controller extends PlatformInAppWebViewController {
  _Controller()
    : super.implementation(
        const PlatformInAppWebViewControllerCreationParams(id: 'sandbox'),
      );
  final evaluated = Completer<void>();
  int stopCalls = 0;
  Completer<Object?>? pendingStop;
  Object? stopError;
  String? body;
  final handlers = <String, JavaScriptHandlerCallback>{};
  @override
  void addJavaScriptHandler({
    required String handlerName,
    required JavaScriptHandlerCallback callback,
  }) {
    handlers[handlerName] = callback;
  }

  final readinessObserved = Completer<void>();
  var documentState = 'complete';
  var bootstrapMarker = true;
  Completer<Object?>? pendingReadiness;
  var readinessCalls = 0;
  final reply = Completer<CallAsyncJavaScriptResult?>();
  @override
  Future<dynamic> evaluateJavascript({
    required String source,
    ContentWorld? contentWorld,
  }) async {
    if (source == codeWorkerStopScript) {
      stopCalls++;
      if (stopError != null) throw stopError!;
      if (pendingStop != null) return pendingStop!.future;
      if (!reply.isCompleted) {
        reply.complete(
          CallAsyncJavaScriptResult(
            value: {'ok': false, 'cancelled': true},
            error: null,
          ),
        );
      }
      return true;
    }
    readinessCalls++;
    if (!readinessObserved.isCompleted) {
      readinessObserved.complete();
    }
    if (pendingReadiness != null) return pendingReadiness!.future;
    if (source == 'document.readyState') return documentState;
    expect(source, contains('ub-code-sandbox'));
    return documentState == 'complete' && bootstrapMarker;
  }

  @override
  Future<CallAsyncJavaScriptResult?> callAsyncJavaScript({
    required String functionBody,
    Map<String, dynamic> arguments = const {},
    ContentWorld? contentWorld,
  }) {
    body = functionBody;
    evaluated.complete();
    return reply.future;
  }
}

class _View extends PlatformHeadlessInAppWebView {
  _View(super.params, this.controller, this.loaded) : super.implementation();
  final _Controller controller;
  final bool loaded;
  @override
  final String id = 'sandbox';
  bool disposed = false;
  int disposeCalls = 0;
  void Function()? afterDisposalAck;
  Completer<void>? pendingRun;
  Object? disposeError;
  Completer<void>? pendingDisposal;
  @override
  PlatformInAppWebViewController get webViewController => controller;
  @override
  Future<void> run() async {
    await pendingRun?.future;
    if (loaded) {
      params.onLoadStop?.call(
        InAppWebViewController.fromPlatform(platform: controller),
        WebUri('about:blank'),
      );
    }
  }

  @override
  Future<void> dispose() async {
    disposeCalls++;
    disposed = true;
    afterDisposalAck?.call();
    if (disposeError != null) throw disposeError!;
    await pendingDisposal?.future;
  }
}

class _Platform extends InAppWebViewPlatform {
  _Platform({this.loaded = true});
  final bool loaded;
  final controller = _Controller();
  Completer<void>? pendingRun;
  late _View view;
  int creations = 0;
  @override
  PlatformHeadlessInAppWebView createPlatformHeadlessInAppWebView(
    PlatformHeadlessInAppWebViewCreationParams params,
  ) {
    creations++;
    view = _View(params, controller, loaded);
    view.pendingRun = pendingRun;
    return view;
  }
}

Future<CodeNativeCleanupDebt> _cleanupDebt(Future<CodeRunResult> running) =>
    running.then<CodeNativeCleanupDebt>(
      (_) => throw TestFailure('An unanswered native call must retain debt.'),
      onError: (Object error) {
        if (error is CodeNativeCleanupDebt) return error;
        throw error;
      },
    );

Future<void> _checkRetainedDebt(
  CodeNativeCleanupDebt debt,
  _Platform platform,
) async {
  expect(platform.view.disposed, true);
  expect(platform.view.disposeCalls, 1);
  var retired = false;
  final retirement = debt.actualRetirement.then<void>((_) {
    retired = true;
  });
  unawaited(retirement);
  final owner = debt.owner as CodeWebViewHandle;
  final first = owner.dispose();
  final second = owner.dispose();
  expect(identical(first, second), true);
  await expectLater(first, throwsA(same(debt)));
  expect(platform.view.disposeCalls, 1);
  expect(retired, false, reason: 'Disposal ACK cannot reply to a native call.');
}

class _Turn extends Fake implements RuntimeTurnScope {
  @override
  TurnAnalytics? get analytics => null;

  @override
  final token = AgentRunCancellationToken(runId: 1, syncId: 'startup');
  @override
  final surface = ToolSurface(tools: [], serverTools: [], aliases: {});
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

class _Dispatcher extends Fake implements RuntimeToolDispatcher {}

class _AdmissionProbe implements AgentCodeSandbox {
  final first = Completer<CodeRunResult>();
  final second = Completer<void>();
  int starts = 0;
  @override
  Future<CodeRunResult> run(CodeRunRequest request) async {
    starts++;
    if (starts == 1) return first.future;
    second.complete();
    return CodeRunResult.fromPayload({'ok': true, 'result': 43});
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const ownershipChannel = MethodChannel(
    'com.pichillilorenzo/flutter_headless_inappwebview',
  );
  final nativeCalls = <MethodCall>[];
  Completer<Map<String, Object?>>? forcedRetirement;
  Object? retirementError;
  var confirmationValid = true;
  String renderer = 'terminated';
  Map<String, Object?> receipt(bool forced) => {
    'retired': confirmationValid,
    'forced': forced,
    'renderer': forced ? renderer : 'not_requested',
    'rendererErrorType': 'none',
  };
  setUp(() {
    nativeCalls.clear();
    forcedRetirement = null;
    retirementError = null;
    confirmationValid = true;
    renderer = 'terminated';
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(ownershipChannel, (call) async {
          nativeCalls.add(call);
          if (call.method == 'ownCodeSandbox') return true;
          expect(call.method, 'retireCodeSandbox');
          if (retirementError != null) throw retirementError!;
          final forced = (call.arguments as Map)['force'] == true;
          if (forced && forcedRetirement != null) {
            return forcedRetirement!.future;
          }
          return receipt(forced);
        });
  });
  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(ownershipChannel, null);
  });

  test(
    'never-replying disposal holds ownership until forced native ACK',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final platform = _Platform();
      InAppWebViewPlatform.instance = platform;
      forcedRetirement = Completer<Map<String, Object?>>();
      platform.controller.reply.complete(
        CallAsyncJavaScriptResult(
          value: {'ok': true, 'result': 42},
          error: null,
        ),
      );
      var released = false;
      final running =
          LimitedCodeSandbox(
            WebViewCodeSandbox(platform: TargetPlatform.android),
          ).run(CodeRunRequest(code: 'return 42;')).then((result) {
            released = true;
            return result;
          });
      platform.view.pendingDisposal = Completer<void>();
      await Future<void>.delayed(const Duration(milliseconds: 2200));
      expect(nativeCalls.last.arguments, containsPair('force', true));
      expect(released, false);
      expect(
        logs.any(
          (line) =>
              line.contains(LogEvents.agentCodeSandboxCleanupJoinTimedOut.id),
        ),
        true,
      );
      expect(
        logs.any(
          (line) =>
              line.contains(LogEvents.agentCodeSandboxRetirementStarted.id),
        ),
        true,
      );
      forcedRetirement!.complete(receipt(true));
      expect((await running).result, 42);
      expect(released, true);
      expect(platform.view.pendingDisposal!.isCompleted, false);
      expect(
        logs,
        contains(
          allOf(
            contains(LogEvents.agentCodeSandboxRetirementOk.id),
            contains('phase=forced'),
            contains('reason=terminated'),
            contains('elapsedMs='),
          ),
        ),
      );
      // A late plugin reply observes the same idempotent native receipt.
      platform.view.pendingDisposal!.complete();
      await Future<void>.delayed(Duration.zero);
      expect(platform.view.disposeCalls, 1);
    },
  );

  test(
    'native retirement timeout retains debt until late confirmation',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final platform = _Platform();
      InAppWebViewPlatform.instance = platform;
      forcedRetirement = Completer<Map<String, Object?>>();
      final running = LimitedCodeSandbox(
        WebViewCodeSandbox(platform: TargetPlatform.android),
      ).run(CodeRunRequest(code: 'return 42;'));
      platform.view.pendingDisposal = Completer<void>();
      platform.controller.reply.complete(
        CallAsyncJavaScriptResult(
          value: {'ok': true, 'result': 42},
          error: null,
        ),
      );
      final debt = await _cleanupDebt(running);
      var retired = false;
      final joined = debt.actualRetirement.then((_) => retired = true);
      expect(retired, false);
      expect(
        logs.any(
          (line) =>
              line.contains(LogEvents.agentCodeSandboxRetirementTimedOut.id),
        ),
        true,
      );
      final probe = _AdmissionProbe();
      final limiter = LimitedCodeSandbox(probe);
      final first = limiter.run(CodeRunRequest(code: 'first'));
      final queued = limiter.run(CodeRunRequest(code: 'queued'));
      await Future<void>.delayed(Duration.zero);
      expect(probe.starts, 1, reason: 'Cleanup debt still owns one permit.');
      forcedRetirement!.complete(receipt(true));
      await joined;
      expect(retired, true);
      await probe.second.future;
      expect((await queued).result, 43);
      probe.first.complete(CodeRunResult.fromPayload({'ok': true}));
      await first;
      platform.view.pendingDisposal!.complete();
      await Future<void>.delayed(Duration.zero);
    },
  );

  test(
    'native retirement rejection keeps debt and logs its error code',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final platform = _Platform();
      InAppWebViewPlatform.instance = platform;
      retirementError = PlatformException(code: 'bounded_operation_failed');
      final running = WebViewCodeSandbox(
        platform: TargetPlatform.android,
      ).run(CodeRunRequest(code: 'return 42;'));
      platform.controller.reply.complete(
        CallAsyncJavaScriptResult(
          value: {'ok': true, 'result': 42},
          error: null,
        ),
      );
      final debt = await _cleanupDebt(running);
      var retired = false;
      unawaited(debt.actualRetirement.then((_) => retired = true));
      await Future<void>.delayed(Duration.zero);
      expect(retired, false);
      expect(
        logs.where(
          (line) =>
              line.contains(LogEvents.agentCodeSandboxRetirementFailed.id),
        ),
        contains(allOf(contains('errorCode='), contains('errorRuntimeType='))),
      );
    },
  );

  test('an invalid native receipt cannot release ownership', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final platform = _Platform();
    InAppWebViewPlatform.instance = platform;
    confirmationValid = false;
    final running = WebViewCodeSandbox(
      platform: TargetPlatform.android,
    ).run(CodeRunRequest(code: 'return 42;'));
    platform.controller.reply.complete(
      CallAsyncJavaScriptResult(value: {'ok': true, 'result': 42}, error: null),
    );
    final debt = await _cleanupDebt(running);
    var retired = false;
    unawaited(debt.actualRetirement.then((_) => retired = true));
    await Future<void>.delayed(Duration.zero);
    expect(retired, false);
    expect(
      logs,
      contains(
        allOf(
          contains(LogEvents.agentCodeSandboxRetirementFailed.id),
          contains('errorCode='),
          contains('errorRuntimeType='),
        ),
      ),
    );
  });

  for (final outcome in ['refused', 'error']) {
    test(
      'renderer $outcome is exported after confirmed view destruction',
      () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        renderer = outcome;
        final platform = _Platform();
        InAppWebViewPlatform.instance = platform;
        final running = WebViewCodeSandbox(
          platform: TargetPlatform.android,
        ).run(CodeRunRequest(code: 'return 42;'));
        platform.view.disposeError = StateError('controlled disposal failure');
        platform.controller.reply.complete(
          CallAsyncJavaScriptResult(
            value: {'ok': true, 'result': 42},
            error: null,
          ),
        );
        expect((await running).ok, true);
        expect(
          logs.where(
            (line) =>
                line.contains(LogEvents.agentCodeSandboxCleanupDegraded.id),
          ),
          contains(
            allOf(contains('errorCode='), contains('errorRuntimeType=')),
          ),
        );
        expect(
          logs.where(
            (line) => line.contains(LogEvents.agentCodeSandboxRetirementOk.id),
          ),
          contains(contains('reason=$outcome')),
        );
      },
    );
  }
  test(
    'day-plan code creates one WebView and retires that same view',
    () async {
      final platform = _Platform();
      InAppWebViewPlatform.instance = platform;
      final running =
          LimitedCodeSandbox(
            WebViewCodeSandbox(platform: TargetPlatform.android),
          ).run(
            CodeRunRequest(
              code: 'return Array.from({length: 16});',
              timeoutMs: 15000,
            ),
          );
      await platform.controller.evaluated.future;
      final originalView = platform.view;
      expect(platform.creations, 1);
      expect(originalView.disposed, false);
      platform.controller.reply.complete(
        CallAsyncJavaScriptResult(
          value: {
            'ok': true,
            'result': [8, 9, 10],
            'console': <Object?>[],
            'output_files': <Object?>[],
            'elapsed_ms': 1,
            'timed_out': false,
          },
          error: null,
        ),
      );
      expect((await running).ok, true);
      expect(platform.creations, 1);
      expect(identical(platform.view, originalView), true);
      expect(originalView.disposeCalls, 1);
      expect(nativeCalls.map((call) => call.method), [
        'ownCodeSandbox',
        'retireCodeSandbox',
      ]);
      expect(nativeCalls.last.arguments, containsPair('force', false));
    },
  );

  test(
    'Android startup failure stays ordinary in model data and session then retries',
    () async {
      final platform = _Platform();
      platform.controller.bootstrapMarker = false;
      InAppWebViewPlatform.instance = platform;
      final turn = _Turn();
      final bridge = CodeRpcBridgeImpl(
        WebViewCodeSandbox(platform: TargetPlatform.android),
        _Dispatcher(),
        loadStdlib: () async => '',
        loadPdf: () async => '',
        loadPdfWorker: () async => '',
        loadXlsx: () async => '',
      );
      final result = await bridge.run(
        turn: turn,
        executeCodeCallId: 'first',
        code: 'print(1);',
      );
      expect(result.error?['code'], 'startup_timeout');
      expect(result.toToolData(), isNot(contains('error_type')));
      expect(result.timedOut, false);
      expect(turn.token.isCancelled, false);
      final outcome = ToolExecutionOutcome.fromKernel(
        KernelInvocationResult(
          kernelName: 'v2_execute_code',
          result: AgentCapabilityResult.ok(result.toToolData()),
          purity: AgentCapabilityPurity.sideEffecting,
          dispatched: true,
        ),
      );
      expect(outcome.outcome, SessionToolOutcome.error);
      expect(outcome.effect, isNot(SessionEffect.unknown));
      expect(platform.controller.evaluated.isCompleted, false);
      final retryPlatform = _Platform();
      retryPlatform.controller.reply.complete(
        CallAsyncJavaScriptResult(
          value: {'ok': true, 'stdout': '42'},
          error: null,
        ),
      );
      InAppWebViewPlatform.instance = retryPlatform;
      final retry = await bridge.run(
        turn: turn,
        executeCodeCallId: 'retry',
        code: 'print(42);',
      );
      expect(retry.stdout, '42');
      expect(retry.error, isNull);
      expect(turn.token.isCancelled, false);
    },
  );

  for (final stuck in ['readiness', 'start', 'dispose']) {
    test('Android startup_timeout survives stuck $stuck cleanup', () async {
      final platform = _Platform(loaded: false);
      platform.controller.bootstrapMarker = false;
      final query = Completer<Object?>();
      if (stuck == 'readiness') platform.controller.pendingReadiness = query;
      InAppWebViewPlatform.instance = platform;
      final start = Completer<void>();
      if (stuck == 'start') platform.pendingRun = start;
      final running = WebViewCodeSandbox(
        platform: TargetPlatform.android,
      ).run(CodeRunRequest(code: 'return 42;', timeoutMs: 30000));
      if (stuck == 'dispose') {
        platform.view.disposeError = StateError('close failed');
      }
      final result = await running.timeout(const Duration(seconds: 15));
      expect(result.error?['code'], 'startup_timeout');
      expect(result.timedOut, false);
      expect(result.cancelled, false);
      expect(platform.controller.evaluated.isCompleted, false);
      expect(platform.view.disposed, true);
      query.complete(true);
      start.complete();
      await Future<void>.delayed(Duration.zero);
    });
  }

  for (final stop in ['answered', 'stuck', 'error', 'dead']) {
    test(
      'Android $stop stop script always disposes and keeps result',
      () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final platform = _Platform();
        InAppWebViewPlatform.instance = platform;
        final cancel = Completer<void>();
        final stopReply = Completer<Object?>();
        if (stop == 'stuck') platform.controller.pendingStop = stopReply;
        if (stop == 'error') {
          platform.controller.stopError = StateError('stop failed');
        }
        final running = WebViewCodeSandbox(platform: TargetPlatform.android)
            .run(
              CodeRunRequest(
                code: 'while(true){}',
                cancellationSignal: cancel.future,
              ),
            );
        await platform.controller.evaluated.future;
        if (stop == 'error') {
          platform.view.afterDisposalAck = () =>
              platform.controller.reply.complete(null);
        }
        expect(platform.controller.body, contains('new Worker'));
        if (stop == 'dead') {
          platform.view.params.onRenderProcessGone!.call(
            InAppWebViewController.fromPlatform(platform: platform.controller),
            RenderProcessGoneDetail(
              didCrash: true,
              rendererPriorityAtExit: RendererPriority.RENDERER_PRIORITY_WAIVED,
            ),
          );
        } else {
          cancel.complete();
        }
        final result = await running.timeout(const Duration(seconds: 10));
        expect(platform.view.disposeCalls, 1);
        expect(platform.controller.stopCalls, stop == 'dead' ? 0 : 1);
        expect(result.cancelled, stop != 'dead');
        if (stop == 'dead') {
          expect(result.error?['code'], 'renderer_terminated');
        }
        if (stop == 'error') {
          expect(
            logs,
            contains(contains(LogEvents.agentCodeSandboxCleanupDegraded.id)),
          );
        }
        // Retire the actual replies after the result, without inventing an ACK.
        stopReply.complete(true);
        if (!platform.controller.reply.isCompleted) {
          platform.controller.reply.complete(null);
        }
        await Future<void>.delayed(Duration.zero);
      },
    );
  }

  test(
    'two Android renderer deaths release slots so a third run starts',
    () async {
      final replies = <Completer<CallAsyncJavaScriptResult?>>[];
      for (var i = 0; i < 2; i++) {
        final platform = _Platform();
        InAppWebViewPlatform.instance = platform;
        replies.add(platform.controller.reply);
        final running = LimitedCodeSandbox(
          WebViewCodeSandbox(platform: TargetPlatform.android),
        ).run(CodeRunRequest(code: 'while(true){}'));
        await platform.controller.evaluated.future;
        platform.view.params.onRenderProcessGone!.call(
          InAppWebViewController.fromPlatform(platform: platform.controller),
          RenderProcessGoneDetail(
            didCrash: true,
            rendererPriorityAtExit: RendererPriority.RENDERER_PRIORITY_WAIVED,
          ),
        );
        // The old implementation throws debt. Accept it here so the third
        // admission is what proves the permit leak, then settle debt in teardown.
        await running.then<void>(
          (_) {},
          onError: (Object error) {
            expect(error, isA<CodeNativeCleanupDebt>());
          },
        );
        expect(platform.view.disposed, true);
      }
      final platform = _Platform();
      InAppWebViewPlatform.instance = platform;
      platform.controller.reply.complete(
        CallAsyncJavaScriptResult(
          value: {'ok': true, 'result': 42},
          error: null,
        ),
      );
      final cancel = Completer<void>();
      final third =
          LimitedCodeSandbox(
            WebViewCodeSandbox(platform: TargetPlatform.android),
          ).run(
            CodeRunRequest(
              code: 'return 42;',
              cancellationSignal: cancel.future,
            ),
          );
      try {
        expect((await third.timeout(const Duration(seconds: 10))).result, 42);
      } finally {
        cancel.complete();
        for (final reply in replies) {
          reply.complete(null);
        }
        await third;
      }
    },
  );

  test(
    'Android Stop keeps the view until admitted native effects settle',
    () async {
      final platform = _Platform();
      InAppWebViewPlatform.instance = platform;
      final cancel = Completer<void>();
      final effect = Completer<Map<String, Object?>>();
      final running = WebViewCodeSandbox(platform: TargetPlatform.android)
          .runWithRpc(
            CodeRunRequest(
              code: 'return await tools.read_file({});',
              rpc: true,
              cancellationSignal: cancel.future,
            ),
            (_, _) => effect.future,
            clockPaused: () => false,
          );
      await platform.controller.evaluated.future;
      final admitted = platform.controller.handlers['ub_tool']!([
        'read_file',
        <String, Object?>{},
      ]);
      cancel.complete();
      await Future<void>.delayed(Duration.zero);
      expect(platform.controller.stopCalls, 1);
      expect(platform.view.disposed, false);
      effect.complete({'content': 'saved'});
      await admitted;
      expect((await running).cancelled, true);
      expect(platform.view.disposed, true);
    },
  );

  test(
    'non-Android native startup has no five second deadline or Worker',
    () async {
      final platform = _Platform();
      platform.controller.bootstrapMarker = false;
      InAppWebViewPlatform.instance = platform;
      platform.controller.reply.complete(
        CallAsyncJavaScriptResult(
          value: {'ok': true, 'result': 42},
          error: null,
        ),
      );
      final running = WebViewCodeSandbox(
        platform: TargetPlatform.windows,
      ).run(CodeRunRequest(code: 'return 42;', timeoutMs: 30000));
      await platform.controller.readinessObserved.future;
      await Future<void>.delayed(const Duration(seconds: 6));
      expect(platform.view.disposed, false);
      platform.controller.bootstrapMarker = true;
      expect((await running).result, 42);
      expect(platform.controller.body, codeSandboxFunctionBody);
      expect(platform.controller.stopCalls, 0);
      final controller = InAppWebViewController.fromPlatform(
        platform: platform.controller,
      );
      expect(
        (await platform.view.params.shouldInterceptRequest!(
          controller,
          WebResourceRequest(
            url: WebUri('data:text/html,'),
            isForMainFrame: true,
          ),
        ))?.statusCode,
        403,
      );
    },
  );

  test('each native owner serves the app bootstrap only once', () async {
    for (var i = 0; i < 2; i++) {
      final platform = _Platform(loaded: false);
      InAppWebViewPlatform.instance = platform;
      platform.controller.reply.complete(
        CallAsyncJavaScriptResult(
          value: {'ok': true, 'result': 42},
          error: null,
        ),
      );
      final running = WebViewCodeSandbox(
        platform: TargetPlatform.android,
      ).run(CodeRunRequest(code: 'return 42;'));
      final controller = InAppWebViewController.fromPlatform(
        platform: platform.controller,
      );
      final request = WebResourceRequest(
        url: WebUri('data:text/html; charset=utf-8;base64,'),
        isForMainFrame: true,
      );
      final intercept = platform.view.params.shouldInterceptRequest!;
      final first = await intercept(controller, request);
      final second = await intercept(controller, request);
      expect((await running).ok, true);
      expect(first?.statusCode, 200);
      expect(second?.statusCode, 403);
    }
  });

  test(
    'native sandbox detects completed bootstrap when load-stop event was lost',
    () async {
      final platform = _Platform(loaded: false);
      InAppWebViewPlatform.instance = platform;
      platform.controller.reply.complete(
        CallAsyncJavaScriptResult(
          value: {'ok': true, 'result': 42},
          error: null,
        ),
      );
      final result = await WebViewCodeSandbox(
        platform: TargetPlatform.iOS,
      ).run(CodeRunRequest(code: 'return 42;', timeoutMs: 15000));
      expect(result.ok, true);
      expect(result.result, 42);
      expect(platform.view.disposed, true);
    },
  );
  test('native bootstrap fails before the long guest work deadline', () async {
    final platform = _Platform(loaded: false);
    platform.controller.documentState = 'loading';
    InAppWebViewPlatform.instance = platform;
    final cancelled = Completer<void>();
    var workExpired = false;
    final running = WebViewCodeSandbox(platform: TargetPlatform.android).run(
      CodeRunRequest(
        code: 'return 42;',
        timeoutMs: 20000,
        onWorkTimeout: () => workExpired = true,
        cancellationSignal: cancelled.future,
      ),
    );
    try {
      final result = await running.timeout(const Duration(seconds: 15));
      expect(result.ok, false);
      expect(result.timedOut, false);
      expect(workExpired, false);
      expect(result.error?['name'], 'SandboxStartupTimeout');
      expect(result.error?['code'], 'startup_timeout');
      expect(result.elapsedMs, inInclusiveRange(4900, 15000));
      expect(platform.controller.evaluated.isCompleted, false);
      expect(platform.view.disposed, true);
    } finally {
      cancelled.complete();
      await running;
    }
  });
  test(
    'Android Stop joins the original native reply after the disposal ACK',
    () async {
      final platform = _Platform();
      InAppWebViewPlatform.instance = platform;
      final cancelled = Completer<void>();
      final replyReleased = Completer<void>();
      unawaited(
        platform.controller.reply.future.then<void>(
          (_) => replyReleased.complete(),
        ),
      );
      final run = WebViewCodeSandbox(platform: TargetPlatform.android).run(
        CodeRunRequest(
          code: 'await new Promise(()=>{});',
          cancellationSignal: cancelled.future,
        ),
      );
      await platform.controller.evaluated.future;
      platform.view.afterDisposalAck = () {
        Timer(const Duration(milliseconds: 20), () {
          platform.controller.reply.complete(null);
        });
      };
      platform.controller.pendingStop = Completer<Object?>()..complete(true);
      cancelled.complete();
      try {
        final result = await run;
        expect(result.cancelled, true);
        expect(replyReleased.isCompleted, true);
        expect(platform.view.disposeCalls, 1);
      } finally {
        await replyReleased.future;
      }
    },
  );
  test(
    'renderer termination retains the original unanswered execution',
    () async {
      final platform = _Platform();
      InAppWebViewPlatform.instance = platform;
      final run = WebViewCodeSandbox(platform: TargetPlatform.iOS).run(
        CodeRunRequest(code: 'await new Promise(()=>{});', timeoutMs: 15000),
      );
      final observedDebt = _cleanupDebt(run);
      CodeNativeCleanupDebt? debt;
      try {
        await platform.controller.evaluated.future;
        platform.view.params.onWebContentProcessDidTerminate?.call(
          InAppWebViewController.fromPlatform(platform: platform.controller),
        );
        debt = await observedDebt;
        await _checkRetainedDebt(debt, platform);
      } finally {
        platform.controller.reply.complete(null);
        await debt?.actualRetirement;
      }
    },
  );
  test(
    'Android renderer crash force-retires unanswered cleanup and keeps its result',
    () async {
      final platform = _Platform();
      InAppWebViewPlatform.instance = platform;
      final running = WebViewCodeSandbox(platform: TargetPlatform.android).run(
        CodeRunRequest(code: 'await new Promise(()=>{});', timeoutMs: 15000),
      );
      try {
        await platform.controller.evaluated.future;
        expect(platform.controller.body, contains('new Worker'));
        expect(
          platform.view.params.initialSettings?.useOnRenderProcessGone,
          true,
        );
        platform.view.params.onRenderProcessGone?.call(
          InAppWebViewController.fromPlatform(platform: platform.controller),
          RenderProcessGoneDetail(
            didCrash: true,
            rendererPriorityAtExit: RendererPriority.RENDERER_PRIORITY_WAIVED,
          ),
        );
        final result = await running.timeout(const Duration(seconds: 10));
        expect(result.ok, false);
        expect(result.error?['code'], 'renderer_terminated');
        expect(result.timedOut, false);
        expect(platform.controller.reply.isCompleted, false);
        expect(platform.controller.stopCalls, 0);
        expect(platform.view.disposeCalls, 1);
      } finally {
        platform.controller.reply.complete(null);
        await running;
      }
    },
  );
  test(
    'malformed native evaluation returns failure and closes the view',
    () async {
      final platform = _Platform();
      InAppWebViewPlatform.instance = platform;
      platform.controller.reply.complete(
        CallAsyncJavaScriptResult(value: 'invalid', error: null),
      );
      final result = await WebViewCodeSandbox(
        platform: TargetPlatform.iOS,
      ).run(CodeRunRequest(code: 'return 42;'));
      expect(result.ok, false);
      expect(result.timedOut, false);
      expect(platform.view.disposed, true);
    },
  );
  test(
    'cancellation stops readiness polling without executing user code',
    () async {
      final platform = _Platform(loaded: false);
      platform.controller.documentState = 'loading';
      InAppWebViewPlatform.instance = platform;
      final cancelled = Completer<void>();
      final run = WebViewCodeSandbox(platform: TargetPlatform.iOS).run(
        CodeRunRequest(
          code: 'return 42;',
          cancellationSignal: cancelled.future,
        ),
      );
      await platform.controller.readinessObserved.future;
      cancelled.complete();
      expect((await run).cancelled, true);
      final polls = platform.controller.readinessCalls;
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(platform.controller.readinessCalls, polls);
      expect(platform.controller.evaluated.isCompleted, false);
      expect(platform.view.disposed, true);
    },
  );
  for (final loadStopDelivered in [false, true]) {
    test(
      'completed blank page does not execute before bootstrap marker (load-stop $loadStopDelivered)',
      () async {
        final platform = _Platform(loaded: loadStopDelivered);
        platform.controller.bootstrapMarker = false;
        platform.controller.reply.complete(
          CallAsyncJavaScriptResult(
            value: {'ok': true, 'result': 42},
            error: null,
          ),
        );
        InAppWebViewPlatform.instance = platform;
        final run = WebViewCodeSandbox(
          platform: TargetPlatform.iOS,
        ).run(CodeRunRequest(code: 'return 42;', timeoutMs: 15000));
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(platform.controller.evaluated.isCompleted, false);
        platform.controller.bootstrapMarker = true;
        expect((await run).result, 42);
        expect(platform.view.disposed, true);
      },
    );
  }
  test(
    'cancellation during a pending readiness query never executes code',
    () async {
      final platform = _Platform(loaded: false);
      final query = Completer<Object?>();
      platform.controller.pendingReadiness = query;
      InAppWebViewPlatform.instance = platform;
      final cancelled = Completer<void>();
      final run = WebViewCodeSandbox(platform: TargetPlatform.iOS).run(
        CodeRunRequest(
          code: 'return 42;',
          cancellationSignal: cancelled.future,
        ),
      );
      final observedDebt = _cleanupDebt(run);
      CodeNativeCleanupDebt? debt;
      try {
        await platform.controller.readinessObserved.future;
        cancelled.complete();
        debt = await observedDebt;
        await _checkRetainedDebt(debt, platform);
        expect(platform.controller.evaluated.isCompleted, false);
      } finally {
        query.complete(true);
        await debt?.actualRetirement;
      }
      expect(platform.controller.evaluated.isCompleted, false);
    },
  );
}
