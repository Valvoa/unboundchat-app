// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;

import '../../../core/async/bounded.dart';
import '../../../core/errors/exceptions.dart';
import '../../logging/log_events.dart';
import '../../logging/app_logger.dart';
import '../../logging/log_fields.dart';
import 'agent_code_sandbox.dart';
import 'code_rpc_deadline.dart';
import 'webview_code_worker.dart';
import 'fixed_pdf_parser.dart';

const codeSandboxCsp =
    "default-src 'none'; script-src 'unsafe-inline' 'unsafe-eval' blob:; worker-src blob:; img-src data: blob:; style-src 'unsafe-inline'";
const codeSandboxHtml =
    '<!doctype html><meta http-equiv="Content-Security-Policy" content="$codeSandboxCsp">'
    '<meta name="ub-code-sandbox" content="ready">';

NavigationActionPolicy blockCodeNavigation() => NavigationActionPolicy.CANCEL;
WebResourceResponse blockCodeRequest() => WebResourceResponse(
  contentType: 'text/plain',
  contentEncoding: 'utf-8',
  data: Uint8List(0),
  statusCode: 403,
  reasonPhrase: 'Blocked',
  headers: const {},
);

/// Serves only the exact app-owned initial data document; all other I/O stays blocked.
WebResourceResponse codeBootstrapResponse(
  Uri uri, {
  required String document,
  required bool isMainFrame,
}) {
  if (!isMainFrame ||
      uri.scheme != 'data' ||
      uri.toString().length > utf8.encode(document).length * 4 + 256) {
    return blockCodeRequest();
  }
  try {
    final data = uri.data;
    if (data == null ||
        data.mimeType != 'text/html' ||
        (data.contentAsBytes().isNotEmpty &&
            data.contentAsString() != document)) {
      return blockCodeRequest();
    }
    // Android reports its initial loadData document with an empty data locator.
    // Always serve our constant page, never caller-supplied URI content. Each
    // fresh native owner admits this response once, before user code starts.
    return WebResourceResponse(
      contentType: 'text/html',
      contentEncoding: 'utf-8',
      data: Uint8List.fromList(utf8.encode(document)),
      statusCode: 200,
      reasonPhrase: 'OK',
    );
    // log-hygiene: ignore Malformed resource identifiers receive the same blocked response.
  } on FormatException {
    return blockCodeRequest();
  }
}

abstract interface class CodeWebViewHandle {
  Future<Map<String, dynamic>> run(CodeRunRequest request);
  Future<void> dispose();
}

/// A WebView handle that can receive JavaScript tool requests.
abstract interface class CodeRpcWebViewHandle implements CodeWebViewHandle {
  Future<Map<String, dynamic>> runWithRpc(
    CodeRunRequest request,
    CodeRpcHandler handler,
  );
}

/// Closes native admission and requests Stop without dropping admitted effects.
abstract interface class CodeStoppingWebViewHandle
    implements CodeWebViewHandle {
  void stopExecution();
}

/// Optional complete guest-job control. Ordinary native WebViews do not
/// implement it and retain their unsupported work-clock behavior.
abstract interface class CodeExecutionWebViewHandle
    implements CodeRpcWebViewHandle {
  CodeExecutionControl get executionControl;

  /// Immutable categorical failure from this original owner, before revocation.
  /// Ordinary cancellation and successfully joined disposal retain null.
  Map<String, Object?>? get executionFailure;
}

typedef CodeWebViewFactory = CodeWebViewHandle Function();

/// Sandbox on a fresh, request-blocking headless WebView per run.
class WebViewCodeSandbox implements AgentCodeRpcSandbox, AgentPdfTextBackend {
  WebViewCodeSandbox({
    CodeWebViewFactory? factory,
    FixedPdfNativeHandle Function()? pdfFactory,
    TargetPlatform? platform,
    this.rpcElapsedTime,
  }) : _factory =
           factory ??
           (() {
             final selected = platform ?? defaultTargetPlatform;
             return selected == TargetPlatform.android
                 ? _AndroidCodeWebViewHandle()
                 : _NativeCodeWebViewHandle(selected);
           }),
       _pdfFactory = pdfFactory ?? _NativePdfWebViewHandle.new;
  final CodeWebViewFactory _factory;

  /// Optional monotonic work clock; production uses the deadline stopwatch.
  final Duration Function()? rpcElapsedTime;
  final FixedPdfNativeHandle Function() _pdfFactory;

  @override
  Future<FixedPdfResult> readPdfText(FixedPdfRequest request) =>
      runOwnedFixedPdf(request, _pdfFactory());

  @override
  Future<CodeRunResult> run(CodeRunRequest request) => _run(request);

  @override
  Future<CodeRunResult> runWithRpc(
    CodeRunRequest request,
    CodeRpcHandler handler, {
    required bool Function() clockPaused,
  }) => _run(request, handler: handler, clockPaused: clockPaused);

  Future<CodeRunResult> _run(
    CodeRunRequest request, {
    CodeRpcHandler? handler,
    bool Function()? clockPaused,
  }) async {
    final timer = Stopwatch()..start();
    final handle = _factory();
    var admissionOpen = true;
    final pendingRpc = <Future<Map<String, Object?>>>{};
    Future<Map<String, Object?>> invokeRpc(
      String tool,
      Map<String, Object?> arguments,
    ) {
      if (!admissionOpen) {
        return Future.value({'error': 'Code execution cancelled.'});
      }
      late Future<Map<String, Object?>> owned;
      owned = Future<Map<String, Object?>>.sync(
        () => handler!(tool, arguments),
      ).whenComplete(() => pendingRpc.remove(owned));
      pendingRpc.add(owned);
      return owned;
    }

    try {
      final work =
          (handler == null
                  ? handle.run(request)
                  : handle is CodeRpcWebViewHandle
                  ? handle.runWithRpc(request, invokeRpc)
                  : Future<Map<String, dynamic>>.error(
                      StateError('Tool RPC is unavailable.'),
                    ))
              .then(CodeRunResult.fromPayload);
      final cancelled = request.cancellationSignal?.then<CodeRunResult>((_) {
        admissionOpen = false;
        final fault = handle is CodeExecutionWebViewHandle
            ? handle.executionFailure
            : null;
        return CodeRunResult(
          ok: false,
          result: null,
          console: const [],
          outputFiles: const [],
          elapsedMs: timer.elapsedMilliseconds,
          timedOut: false,
          cancelled: true,
          error: fault,
        );
      });
      final pending = cancelled == null ? work : Future.any([work, cancelled]);
      if (handler != null) {
        return await waitForCodeRpcDeadline(
          pending,
          timeout: Duration(milliseconds: request.timeoutMs),
          // The trusted bridge requires physical park where supported and a
          // real approval quorum otherwise. Guest code cannot refund its clock.
          clockPaused: () =>
              (clockPaused?.call() ?? false) &&
              (handle is! CodeExecutionWebViewHandle ||
                  !handle.executionControl.supported ||
                  handle.executionControl.isPaused),
          onTimeout: LogEvents.agentCodeSandboxRunTimedOut,
          elapsedTime: rpcElapsedTime,
        );
      }
      return await bounded<CodeRunResult>(
        pending,
        within: Duration(milliseconds: request.timeoutMs),
        onTimeout: LogEvents.agentCodeSandboxRunTimedOut,
      );
    } on _NativeSandboxStartupTimeout {
      admissionOpen = false;
      AppLogger.instance.event(LogEvents.agentCodeSandboxStartupTimedOut);
      return CodeRunResult(
        ok: false,
        result: null,
        console: const [],
        outputFiles: const [],
        elapsedMs: timer.elapsedMilliseconds,
        timedOut: false,
        error: const {
          'name': 'SandboxStartupTimeout',
          'code': 'startup_timeout',
          'message':
              'The code sandbox did not start within 5 seconds. Retry the code in a fresh sandbox.',
        },
      );
      // log-hygiene: ignore bounded emits agent.code_sandbox_run.timedOut before this typed result.
    } on TimeoutException {
      admissionOpen = false;
      request.onWorkTimeout?.call();
      return CodeRunResult.timedOut(timer.elapsedMilliseconds);
    } on CodeNativeCleanupDebt {
      rethrow;
    } on Object catch (error) {
      AppLogger.instance.event(
        LogEvents.agentCodeSandboxRunFailed,
        fields: {
          'reason': LogValue.token(
            error is _NativeSandboxFailure ? error.reason : 'execution_failed',
          ),
          'causeType': LogValue.errorType(error),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.boundedOperationFailed),
        },
      );
      return CodeRunResult(
        ok: false,
        result: null,
        console: const [],
        outputFiles: const [],
        elapsedMs: timer.elapsedMilliseconds,
        timedOut: false,
        error: {
          'name': 'SandboxError',
          'message': 'The code sandbox could not run.',
          if (handle is _AndroidCodeWebViewHandle &&
              error is _NativeSandboxFailure)
            'code': error.reason,
        },
      );
    } finally {
      admissionOpen = false;
      request.onAdmissionClosed?.call();
      // Stop the guest now, but keep the view until every admitted Dart tool
      // has settled. A view-close ACK cannot stand in for an effect receipt.
      // Other adapters own revocation inside dispose; start that original
      // close now so a permission wait cannot deadlock before cancellation.
      final Future<void>? alreadyClosing;
      if (handle is CodeStoppingWebViewHandle) {
        handle.stopExecution();
        alreadyClosing = null;
      } else {
        alreadyClosing = Future<void>.sync(handle.dispose);
      }
      Object? nativeFailure;
      final observedClose = alreadyClosing?.then<void>(
        (_) {},
        onError: (Object error) {
          AppLogger.instance.event(
            error is TimeoutException
                ? LogEvents.agentCodeObservationTimedOut
                : LogEvents.agentCodeObservationDegraded,
            fields: asyncFailureFields(
              error,
              source: 'webview_code_sandbox',
              operation: 'run',
              category: 'agent',
            ),
          );

          nativeFailure = error;
        },
      );
      Object? rpcFailure;
      StackTrace? rpcStack;
      await Future.wait(pendingRpc.toList()).then<void>(
        (_) {},
        onError: (Object error, StackTrace stack) {
          AppLogger.instance.event(
            error is TimeoutException
                ? LogEvents.agentCodeObservationTimedOut
                : LogEvents.agentCodeObservationDegraded,
            fields: asyncFailureFields(
              error,
              source: 'webview_code_sandbox',
              operation: 'run',
              category: 'agent',
            ),
          );

          rpcFailure = error;
          rpcStack = stack;
        },
      );
      final nativeJoin = alreadyClosing ?? Future<void>.sync(handle.dispose);
      await (observedClose ??
          nativeJoin.then<void>(
            (_) {},
            onError: (Object error) {
              AppLogger.instance.event(
                error is TimeoutException
                    ? LogEvents.agentCodeObservationTimedOut
                    : LogEvents.agentCodeObservationDegraded,
                fields: asyncFailureFields(
                  error,
                  source: 'webview_code_sandbox',
                  operation: 'run',
                  category: 'agent',
                ),
              );

              nativeFailure = error;
            },
          ));
      if (nativeFailure case CodeNativeCleanupDebt debt) {
        throw debt;
      } else if (nativeFailure != null) {
        throw CodeNativeCleanupDebt(
          owner: handle,
          actualRetirement: nativeJoin,
        );
      }
      if (rpcFailure != null) Error.throwWithStackTrace(rpcFailure!, rpcStack!);
    }
  }
}

class _NativeSandboxFailure implements Exception {
  const _NativeSandboxFailure(this.reason);
  final String reason;
}

final class _NativeSandboxStartupTimeout extends _NativeSandboxFailure {
  const _NativeSandboxStartupTimeout() : super('startup_timeout');
}

class _AndroidCodeWebViewHandle extends _NativeCodeWebViewHandle
    implements CodeStoppingWebViewHandle {
  _AndroidCodeWebViewHandle() : super(TargetPlatform.android);
}

class _NativeCodeWebViewHandle implements CodeRpcWebViewHandle {
  _NativeCodeWebViewHandle(this.platform);
  final TargetPlatform platform;
  bool get isAndroid => platform == TargetPlatform.android;
  HeadlessInAppWebView? _view;
  bool _disposed = false;
  bool _workerStarted = false;
  bool _rendererDead = false;
  final _failure = Completer<String>();
  final _physical = <Future<void>>{};
  Future<void>? _disposing;
  Future<void>? _stopping;
  static const _androidOwnership = MethodChannel(
    'com.pichillilorenzo/flutter_headless_inappwebview',
  );
  final _retired = Completer<void>();

  Future<void> _confirmRetirement(String id, {required bool force}) async {
    final elapsed = Stopwatch()..start();
    if (!force) {
      AppLogger.instance.event(
        LogEvents.agentCodeSandboxRetirementStarted,
        fields: {'phase': LogValue.token('normal')},
      );
    }
    final receipt = await _androidOwnership.invokeMapMethod<String, Object?>(
      'retireCodeSandbox',
      {'id': id, 'force': force},
    );
    if (receipt?['retired'] != true) {
      throw StateError('Native WebView retirement was not confirmed');
    }
    AppLogger.instance.event(
      LogEvents.agentCodeSandboxRetirementOk,
      fields: {
        'phase': LogValue.token(
          receipt?['forced'] == true ? 'forced' : 'normal',
        ),
        'elapsedMs': LogValue.elapsed(elapsed.elapsed),
        'reason': LogValue.token(switch (receipt?['renderer']) {
          'terminated' => 'terminated',
          'unavailable' => 'unavailable',
          'not_running' => 'not_running',
          'refused' => 'refused',
          'error' => 'error',
          _ => 'not_requested',
        }),
      },
    );
    if (receipt?['renderer'] == 'error' || receipt?['renderer'] == 'refused') {
      AppLogger.instance.event(
        LogEvents.agentCodeSandboxCleanupDegraded,
        fields: {
          'errorRuntimeType': LogValue.errorType(
            StateError('Native renderer termination unavailable'),
          ),
          'errorCode': LogValue.errorCode(AppErrorCode.boundedOperationFailed),
        },
      );
    }
    _view = null;
    _physical.clear();
    if (!_retired.isCompleted) _retired.complete();
  }

  Future<T> _track<T>(Future<T> original) {
    late Future<void> joined;
    joined = original
        .then<void>(
          (_) {},
          // log-hygiene: ignore the run that awaits this future logs its failure once
          onError: (Object error) {
            // Original run's failure observer reports this completed method failure.
          },
        )
        .whenComplete(() => _physical.remove(joined));
    _physical.add(joined);
    return original;
  }

  @override
  Future<Map<String, dynamic>> run(CodeRunRequest request) => _run(request);

  @override
  Future<Map<String, dynamic>> runWithRpc(
    CodeRunRequest request,
    CodeRpcHandler handler,
  ) => _run(request, handler: handler);

  Future<Map<String, dynamic>> _run(
    CodeRunRequest request, {
    CodeRpcHandler? handler,
  }) async {
    final ready = Completer<InAppWebViewController>();
    final failure = _failure;
    void fail(String cause) {
      if (cause == 'renderer_terminated') _rendererDead = true;
      if (!failure.isCompleted) failure.complete(cause);
    }

    Future<T> untilFailure<T>(Future<T> work) => Future.any([
      work,
      failure.future.then<T>((cause) {
        if (cause == 'startup_timeout') {
          throw const _NativeSandboxStartupTimeout();
        }
        throw _NativeSandboxFailure(cause);
      }),
    ]);
    var bootstrapServed = false;
    _view = HeadlessInAppWebView(
      initialData: InAppWebViewInitialData(data: codeSandboxHtml),
      initialSettings: InAppWebViewSettings(
        javaScriptEnabled: true,
        useOnRenderProcessGone: true,
        // Android's cookie store is process-wide: incognito would wipe the
        // agent browser's and the app's cookies. Network is blocked anyway.
        incognito: !isAndroid,
        cacheEnabled: false,
        javaScriptCanOpenWindowsAutomatically: false,
        supportMultipleWindows: false,
        useShouldOverrideUrlLoading: true,
        useShouldInterceptRequest:
            isAndroid || platform == TargetPlatform.windows,
        allowFileAccess: false,
        allowFileAccessFromFileURLs: false,
        allowUniversalAccessFromFileURLs: false,
        databaseEnabled: false,
        domStorageEnabled: false,
        contentBlockers:
            platform == TargetPlatform.iOS || platform == TargetPlatform.macOS
            ? [
                // WebKit rule lists have no alternation; a catch-all `.*`
                // could also match the initial data document.
                for (final filter in const ['^https?://', '^wss?://'])
                  ContentBlocker(
                    trigger: ContentBlockerTrigger(urlFilter: filter),
                    action: ContentBlockerAction(
                      type: ContentBlockerActionType.BLOCK,
                    ),
                  ),
              ]
            : [],
      ),
      shouldOverrideUrlLoading: (controller, action) async =>
          blockCodeNavigation(),
      shouldInterceptRequest: (controller, request) async {
        if (!isAndroid) return blockCodeRequest();
        if (bootstrapServed) return blockCodeRequest();
        final response = codeBootstrapResponse(
          request.url,
          document: codeSandboxHtml,
          isMainFrame: request.isForMainFrame == true,
        );
        if (response.statusCode == 200) bootstrapServed = true;
        return response;
      },
      onReceivedError: (controller, request, error) {
        if (!ready.isCompleted && request.isForMainFrame != false) {
          fail('bootstrap_failed');
        }
      },
      onRenderProcessGone: (controller, detail) => fail('renderer_terminated'),
      onWebContentProcessDidTerminate: (controller) =>
          fail('renderer_terminated'),
    );
    final startupDeadline = isAndroid
        ? Timer(const Duration(seconds: 5), () => fail('startup_timeout'))
        : null;
    late final InAppWebViewController controller;
    try {
      if (isAndroid) {
        await untilFailure(
          _track(
            _androidOwnership.invokeMethod<void>('ownCodeSandbox', {
              'id': _view!.id,
            }),
          ),
        );
      }
      await untilFailure(_track(_view!.run()));
      // Native load events can be lost or describe the initial blank document.
      // Require our marked, fully parsed bootstrap before executing any code.
      while (!ready.isCompleted && !_disposed) {
        final controller = _view?.webViewController;
        if (controller != null) {
          final state = await untilFailure(
            _track(
              controller.evaluateJavascript(
                source: '''document.readyState === 'complete' &&
                document.querySelector('meta[name="ub-code-sandbox"][content="ready"]') !== null''',
              ),
            ),
          );
          if (state == true && !ready.isCompleted) {
            ready.complete(controller);
          }
        }
        if (!ready.isCompleted) {
          await untilFailure(
            Future<void>.delayed(const Duration(milliseconds: 50)),
          );
        }
      }
      if (_disposed) throw StateError('Code sandbox disposed');
      controller = await untilFailure(ready.future);
    } finally {
      startupDeadline?.cancel();
    }
    if (_disposed) throw StateError('Code sandbox disposed');
    if (handler != null) {
      controller.addJavaScriptHandler(
        handlerName: 'ub_tool',
        callback: (args) async {
          if (args.length != 2 || args[0] is! String || args[1] is! Map) {
            return {'error': 'Invalid tool RPC request.'};
          }
          return handler(
            args[0] as String,
            (args[1] as Map).cast<String, Object?>(),
          );
        },
      );
    }
    _workerStarted = isAndroid;
    final evaluation = await untilFailure(
      _track(
        controller.callAsyncJavaScript(
          functionBody: _workerStarted
              ? codeWorkerHostBody(codeSandboxFunctionBody)
              : codeSandboxFunctionBody,
          arguments: {
            'code': request.code,
            'inputs': request.inputs.map((input) => input.toPayload()).toList(),
            'rpcEnabled': handler != null,
            'stdlibSource': request.stdlibSource,
            'pdfSource': request.pdfSource,
            'pdfWorkerSource': request.pdfWorkerSource,
            'xlsxSource': request.xlsxSource,
          },
          contentWorld: handler != null || isAndroid
              ? ContentWorld.PAGE
              : ContentWorld.world(name: 'unboundCode'),
        ),
      ),
    );
    if (evaluation?.error != null || evaluation?.value is! Map) {
      throw StateError('Code sandbox returned an invalid reply');
    }
    return Map<String, dynamic>.from(evaluation!.value as Map);
  }

  @override
  Future<void> dispose() => _disposing ??= _dispose();

  void stopExecution() {
    if (_disposed) return;
    _disposed = true;
    if (!_failure.isCompleted) _failure.complete('disposed');
    final controller = _view?.webViewController;
    if (_workerStarted && !_rendererDead && controller != null) {
      _stopping =
          _track(
            Future<dynamic>.sync(
              () => controller.evaluateJavascript(source: codeWorkerStopScript),
            ),
          ).then<void>(
            (_) {},
            onError: (Object error) {
              // Observe once, even if disposal must wait for admitted Dart effects.
              // The bounded join below still reports a missing reply as a timeout.
              AppLogger.instance.event(
                LogEvents.agentCodeSandboxCleanupDegraded,
                fields: {'causeType': LogValue.errorType(error)},
              );
            },
          );
    }
  }

  Future<void> _dispose() async {
    final budget = Stopwatch()..start();
    stopExecution();
    final view = _view;
    final closing = Future<void>.sync(() async {
      try {
        if (isAndroid && _stopping != null) {
          await boundedOr<void>(
            _stopping!,
            fallback: null,
            within: const Duration(milliseconds: 500),
            onFailure: LogEvents.agentCodeSandboxCleanupJoinTimedOut,
          );
        }
      } finally {
        if (view != null) await view.dispose();
      }
    });
    final calls = Future.wait(_physical.toList());
    final original = Future.wait<void>([closing, calls.then<void>((_) {})])
        .then<void>((_) async {
          if (isAndroid && view != null && !_retired.isCompleted) {
            await _confirmRetirement(view.id, force: false);
          } else {
            _view = null;
          }
        });
    // Observe early rejection. Non-Android exposes this join through cleanup
    // debt; Android requests forced retirement after the bounded join.
    unawaited(
      original.then<void>(
        (_) {},
        onError: (Object error) {
          AppLogger.instance.event(
            error is TimeoutException
                ? LogEvents.agentCodeObservationTimedOut
                : LogEvents.agentCodeObservationDegraded,
            fields: asyncFailureFields(
              error,
              source: 'webview_code_sandbox',
              operation: 'dispose',
              category: 'agent',
            ),
          );
        },
      ),
    );
    if (!isAndroid) {
      try {
        await closing;
      } on Object {
        throw CodeNativeCleanupDebt(owner: this, actualRetirement: original);
      }
      if (_physical.isNotEmpty) {
        throw CodeNativeCleanupDebt(owner: this, actualRetirement: original);
      }
      await original;
      return;
    }
    try {
      // The disposal ACK may precede actual native destruction and its pending
      // method replies. Join those original replies within a separate shutdown
      // budget; the work deadline is unchanged. Never turn an ACK into a reply.
      await bounded<void>(
        original,
        within: Duration(
          microseconds: (2000000 - budget.elapsedMicroseconds).clamp(
            0,
            2000000,
          ),
        ),
        onTimeout: LogEvents.agentCodeSandboxCleanupJoinTimedOut,
      );
    } on Object catch (error) {
      AppLogger.instance.event(
        LogEvents.agentCodeSandboxRetirementStarted,
        fields: {
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.boundedOperationFailed),
          'phase': LogValue.token('forced'),
        },
      );
      final forced = view == null
          ? Future<void>.error(StateError('Native owner is unavailable'))
          : _confirmRetirement(view.id, force: true);
      try {
        await bounded<void>(
          forced,
          within: const Duration(seconds: 2),
          onTimeout: LogEvents.agentCodeSandboxRetirementTimedOut,
          onFailure: LogEvents.agentCodeSandboxRetirementFailed,
        );
      } on Object {
        // bounded owns diagnostics. A late native confirmation alone can settle
        // this debt; old plugin replies and timeouts cannot release capacity.
        throw CodeNativeCleanupDebt(
          owner: this,
          actualRetirement: _retired.future,
        );
      }
    }
  }
}

// Android runs this inside its owned Worker; other native platforms use a
// WebView content world. Only a JSON-shaped reply crosses back; no path is exposed.
const codeSandboxFunctionBody = r'''
const started = Date.now();
const enc = new TextEncoder(), dec = new TextDecoder('utf-8', {fatal:true});
const entries = [], outputs = [];
let consoleBytes = 0, outputBytes = 0;
const consoleLimit = rpcEnabled ? 5_000_000 : 32768;
const asText = x => { try { return typeof x === 'string' ? x : JSON.stringify(x) ?? String(x); } catch { return '[unserializable]'; } };
const console = {};
for (const level of ['log','info','warn','error']) console[level] = (...args) => {
  if (consoleBytes >= consoleLimit) return;
  let value = args.map(asText).join(' '), bytes = enc.encode(value);
  if (bytes.length > consoleLimit - consoleBytes) {
    if (consoleLimit - consoleBytes <= 11) return;
    // Use a fresh decoder so an incomplete final code point is omitted,
    // independently of strict workspace input decoding.
    value = new TextDecoder('utf-8', {fatal:true}).decode(
      bytes.subarray(0,consoleLimit-consoleBytes-11), {stream:true}) + '[truncated]';
  }
  consoleBytes += enc.encode(value).length;
  entries.push({level,text:value});
};
const from64 = s => Uint8Array.from(atob(s), c => c.charCodeAt(0));
const to64 = bytes => { let s=''; for(let i=0;i<bytes.length;i+=32768) s += String.fromCharCode(...bytes.subarray(i,i+32768)); return btoa(s); };
const find = name => { const file = inputs.find(x => x.name === name); if (!file) throw new Error('Input file not found'); return from64(file.base64); };
const ub = Object.freeze({
  files: Object.freeze(inputs.map(x => Object.freeze({name:x.name,mime_type:x.mime_type,bytes:x.bytes}))),
  readBytes: async name => find(name),
  readText: async name => dec.decode(find(name)),
  readJson: async name => JSON.parse(dec.decode(find(name))),
  writeFile: (name,content,mimeType) => {
    if (rpcEnabled) throw new Error('Use tools.write_file in execute_code');
    if(outputs.length >= 10) throw new Error('Too many output files');
    if(typeof name !== 'string') throw new TypeError('File name must be text');
    name = name.replaceAll('\\','/').split('/').pop().replace(/[\x00-\x1f\x7f]/g,'').trim();
    if(!name || name==='.' || name==='..' || name.length>120) throw new Error('Invalid output file name');
    const isText = typeof content === 'string';
    if(!isText && !(content instanceof Uint8Array)) throw new TypeError('Content must be text or Uint8Array');
    const bytes = isText ? enc.encode(content) : content;
    if(outputBytes + bytes.length > 10*1024*1024) throw new Error('Output files exceed 10 MB');
    outputBytes += bytes.length;
    const mime = typeof mimeType === 'string' && mimeType.length <= 100 && /^[a-z0-9.+-]+\/[a-z0-9.+-]+$/i.test(mimeType) ? mimeType : (isText ? 'text/plain':'application/octet-stream');
    outputs.push({name,mime_type:mime,bytes:bytes.length,base64:to64(bytes),is_text:isText});
  }
});
Object.defineProperty(globalThis,'ub',{value:ub,writable:false,configurable:false});
if (typeof Navigator !== 'undefined') Object.defineProperty(Navigator.prototype,'sendBeacon',{value:()=>false});
const sandboxRpc = typeof globalThis.ubWorkerRpc === 'function' ? globalThis.ubWorkerRpc : (name,args)=>window.flutter_inappwebview.callHandler('ub_tool',name,args);
const tools = rpcEnabled ? Object.freeze(new Proxy({}, {
  get: (_, name) => async args => {
    if (typeof name !== 'string' || !args || typeof args !== 'object' || Array.isArray(args)) throw new TypeError('Tool arguments must be an object');
    const reply = await sandboxRpc(name, args);
    if (reply && reply.error) {
      const error = new Error(String(reply.error));
      if (reply.error_type === 'rpc_type_error') error.name = 'ToolBridgeTypeError';
      if (reply.error_type === 'rpc_bridge_failed') error.name = 'ToolBridgeError';
      throw error;
    }
    return reply;
  }
})) : undefined;
const print = (...args) => console.log(...args);
try {
  const pdfPrelude = pdfSource ? `const pdfModuleUrl=URL.createObjectURL(new Blob([pdfSource],{type:'text/javascript'})); const pdfWorkerUrl=URL.createObjectURL(new Blob([pdfWorkerSource],{type:'text/javascript'})); const PDFJS=await import(pdfModuleUrl); PDFJS.GlobalWorkerOptions.workerSrc=pdfWorkerUrl;` : '';
  let result = await new Function('ub','console','tools','print','pdfSource','pdfWorkerSource',`return (async () => {\n${pdfPrelude}\n${stdlibSource}\n${xlsxSource}\n${code}\n})()`)(ub,console,tools,print,pdfSource,pdfWorkerSource);
  const serialized = JSON.stringify(result);
  if(serialized === undefined) result = null;
  else if(enc.encode(serialized).length > 32768) result = '[truncated: result exceeded 32 KB]';
  else result = JSON.parse(serialized);
  return {ok:true,result,console:entries,stdout:rpcEnabled ? entries.map(x=>x.text).join('\n') : null,output_files:outputs,elapsed_ms:Date.now()-started,timed_out:false};
} catch(error) {
  const match = String(error?.stack ?? '').match(/<anonymous>:(\d+):(\d+)/);
  return {ok:false,result:null,console:entries,stdout:rpcEnabled ? entries.map(x=>x.text).join('\n') : null,output_files:[],error:{name:String(error?.name ?? 'Error').slice(0,80),message:String(error?.message ?? error).slice(0,600),...(match ? {line:Math.max(1,Number(match[1])-3),column:Number(match[2])}:{})},elapsed_ms:Date.now()-started,timed_out:false};
}
''';

const _fixedPdfHtml =
    '<!doctype html><meta http-equiv="Content-Security-Policy" '
    'content="default-src \'none\'; script-src blob:; worker-src blob:">'
    '<meta name="ub-fixed-pdf" content="ready">';

/// Separate native page: it never receives public code or a tool RPC binding.
final class _NativePdfWebViewHandle implements FixedPdfNativeHandle {
  HeadlessInAppWebView? _view;
  final _physical = <Future<void>>{};
  final _revoked = Completer<void>();
  final _retired = Completer<void>();
  Future<void>? _closing;
  bool _closed = false;

  Future<T> _track<T>(Future<T> original) {
    late Future<void> joined;
    joined = original
        .then<void>(
          (_) {},
          // log-hygiene: ignore the run that awaits this future logs its failure once
          onError: (Object error) {
            // The owned run observes the actual completed plugin method failure.
          },
        )
        .whenComplete(() => _physical.remove(joined));
    _physical.add(joined);
    return original;
  }

  Future<T> _live<T>(Future<T> original) => Future.any([
    original,
    _revoked.future.then<T>((_) => throw StateError('PDF native page closed.')),
  ]);
  void _revoke() {
    if (!_revoked.isCompleted) _revoked.complete();
  }

  @override
  Future<void> get actualRetirement => _retired.future;

  @override
  Future<Map<String, dynamic>> run(
    FixedPdfRequest request,
    FixedPdfPrograms programs,
    void Function(Map<String, dynamic>) acceptChunk,
  ) async {
    if (_closed || _view != null) {
      throw StateError('PDF native admission closed.');
    }
    var bootstrapServed = false;
    _view = HeadlessInAppWebView(
      initialData: InAppWebViewInitialData(data: _fixedPdfHtml),
      initialSettings: InAppWebViewSettings(
        javaScriptEnabled: true,
        useOnRenderProcessGone: true,
        incognito: !Platform.isAndroid,
        cacheEnabled: false,
        javaScriptCanOpenWindowsAutomatically: false,
        supportMultipleWindows: false,
        useShouldOverrideUrlLoading: true,
        useShouldInterceptRequest: Platform.isAndroid || Platform.isWindows,
        allowFileAccess: false,
        allowFileAccessFromFileURLs: false,
        allowUniversalAccessFromFileURLs: false,
        databaseEnabled: false,
        domStorageEnabled: false,
        contentBlockers: Platform.isIOS || Platform.isMacOS
            ? [
                for (final filter in const ['^https?://', '^wss?://'])
                  ContentBlocker(
                    trigger: ContentBlockerTrigger(urlFilter: filter),
                    action: ContentBlockerAction(
                      type: ContentBlockerActionType.BLOCK,
                    ),
                  ),
              ]
            : [],
      ),
      shouldOverrideUrlLoading: (controller, action) async =>
          blockCodeNavigation(),
      shouldInterceptRequest: (controller, request) async {
        if (!Platform.isAndroid) return blockCodeRequest();
        if (bootstrapServed) return blockCodeRequest();
        final response = codeBootstrapResponse(
          request.url,
          document: _fixedPdfHtml,
          isMainFrame: request.isForMainFrame == true,
        );
        if (response.statusCode == 200) bootstrapServed = true;
        return response;
      },
      onReceivedError: (controller, request, error) {
        if (request.isForMainFrame != false) _revoke();
      },
      onRenderProcessGone: (controller, detail) => _revoke(),
      onWebContentProcessDidTerminate: (controller) => _revoke(),
    );
    await _live(_track(_view!.run()));
    InAppWebViewController? controller;
    while (!_closed) {
      request.checkCurrent?.call();
      final current = _view?.webViewController;
      if (current != null) {
        final ready = await _live(
          _track(
            current.evaluateJavascript(
              source: '''document.readyState === 'complete' &&
            document.querySelector('meta[name="ub-fixed-pdf"][content="ready"]') !== null''',
            ),
          ),
        );
        if (ready == true) {
          controller = current;
          break;
        }
      }
      await _live(Future<void>.delayed(const Duration(milliseconds: 50)));
    }
    if (_closed || controller == null) {
      throw StateError('PDF native page closed.');
    }
    controller.addJavaScriptHandler(
      handlerName: 'ub_fixed_pdf_chunk',
      callback: (arguments) {
        if (_closed || arguments.length != 1 || arguments.single is! Map) {
          throw const FormatException('Invalid fixed PDF callback.');
        }
        final frame = Map<String, dynamic>.from(arguments.single as Map);
        if (utf8.encode(jsonEncode(frame)).length > fixedPdfFrameBytes) {
          throw const FormatException('PDF callback bound exceeded.');
        }
        acceptChunk(frame);
        return true;
      },
    );
    request.checkCurrent?.call();
    final result = await _live(
      _track(
        controller.callAsyncJavaScript(
          functionBody: r'''
Object.defineProperty(Navigator.prototype, 'sendBeacon', {value: () => false});
const url = URL.createObjectURL(new Blob([parser], {type:'text/javascript'}));
try {
  const {extractFixedPdf} = await import(url);
  const binary = atob(base64);
  const bytes = new Uint8Array(binary.length);
  for (let index = 0; index < binary.length; index++) {
    bytes[index] = binary.charCodeAt(index);
  }
  return await extractFixedPdf({bytes,
    pdf, pdfWorker}, async frame => {
      const accepted = await window.flutter_inappwebview.callHandler('ub_fixed_pdf_chunk', frame);
      if (accepted !== true) throw new Error('chunk_refused');
    });
} finally { URL.revokeObjectURL(url); }
''',
          arguments: programs.payload(request),
          contentWorld: ContentWorld.PAGE,
        ),
      ),
    );
    if (result?.error != null || result?.value is! Map) {
      throw const FormatException('Invalid fixed PDF native result.');
    }
    return Map<String, dynamic>.from(result!.value as Map);
  }

  @override
  Future<void> close() => _closing ??= _close();
  Future<void> _close() async {
    _closed = true;
    _revoke();
    final view = _view;
    // Retain the original view even if its close fails; the debt owns this handle.
    if (view != null) await view.dispose();
    await Future.wait(_physical.toList());
    _view = null;
    if (!_retired.isCompleted) _retired.complete();
  }
}
