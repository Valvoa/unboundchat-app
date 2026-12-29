// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_fields.dart';
import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../../../core/async/bounded.dart';
import '../../../features/agent/domain/agent_permission.dart';
import '../../logging/log_events.dart';
import 'agent_code_sandbox.dart';
import 'code_rpc_deadline.dart';
import 'code_sandbox_process_owner.dart';
import 'fixed_pdf_parser.dart';

/// Fixed install paths of the Linux sandbox helper; never discovered via PATH.
class PlaywrightCodePaths {
  const PlaywrightCodePaths({
    required this.node,
    required this.helper,
    required this.chromium,
  });
  factory PlaywrightCodePaths.bundled() {
    final root = File(Platform.resolvedExecutable).parent.path;
    return PlaywrightCodePaths(
      node: '$root/data/browser/runtime/bin/node',
      helper: '$root/data/browser/sandbox.mjs',
      chromium:
          '$root/data/browser/chromium/chrome-headless-shell-linux64/chrome-headless-shell',
    );
  }
  final String node;
  final String helper;
  final String chromium;
}

/// Linux sandbox: an offline Chromium page driven by the bundled Node helper.
class PlaywrightCodeSandbox
    implements AgentCodeRpcSandbox, AgentPdfTextBackend {
  PlaywrightCodeSandbox({
    PlaywrightCodePaths? paths,
    @visibleForTesting this.enableKernelQuiescence = true,
    @visibleForTesting this.onOwnerReady,
    @visibleForTesting this.rpcElapsedTime,
    @visibleForTesting this.pdfWorkBudget = fixedPdfWorkBudget,
  }) : paths = paths ?? PlaywrightCodePaths.bundled();
  final PlaywrightCodePaths paths;
  final bool enableKernelQuiescence;

  /// Fixture clock advances only after real native admission and suspension.
  final Duration Function()? rpcElapsedTime;

  /// Large transport fixtures need CPU headroom; production retains 60 seconds.
  final Duration pdfWorkBudget;

  /// Local fixture admission hook; production has no qualification dependency.
  final Future<void> Function(CodeSandboxProcessOwner)? onOwnerReady;

  @override
  Future<CodeRunResult> run(CodeRunRequest request) => _run(request);

  @override
  Future<CodeRunResult> runWithRpc(
    CodeRunRequest request,
    CodeRpcHandler handler, {
    required bool Function() clockPaused,
  }) => _run(request, handler: handler, clockPaused: clockPaused);

  @override
  Future<FixedPdfResult> readPdfText(FixedPdfRequest request) =>
      runOwnedFixedPdf(
        request,
        _PlaywrightPdfHandle(paths, onOwnerReady, pdfWorkBudget),
        workBudget: pdfWorkBudget,
      );

  Future<CodeRunResult> _run(
    CodeRunRequest request, {
    CodeRpcHandler? handler,
    bool Function()? clockPaused,
  }) async {
    final clock = Stopwatch()..start();
    CodeSandboxProcessOwner? child;
    var active = true;
    final pendingRpc = <Future<void>>{};
    try {
      child = await CodeSandboxProcessOwner.start(
        node: paths.node,
        guardian: '${File(paths.helper).parent.path}/code_process_owner.mjs',
        // Existing permission waits may last 24 hours. The kernel cap preserves
        // that contract while independently bounding working/cleanup lifetime.
        lifetime:
            AgentPermissionRequest.maximumWait +
            Duration(milliseconds: request.timeoutMs + 60000),
        cancellationSignal: request.cancellationSignal,
        enableQuiescence: enableKernelQuiescence,
      );
      final process = child;
      if (process.cancelledBeforeReady) {
        return CodeRunResult.cancelled(clock.elapsedMilliseconds);
      }
      // child is already owned by finally, including a failing/held hook.
      await onOwnerReady?.call(process);
      final reply = Completer<CodeRunResult>();
      void sendRpcResult(int id, Map<String, Object?> result) {
        if (!active || reply.isCompleted) return;
        try {
          process.send({'type': 'tool_rpc_result', 'id': id, 'result': result});
          // log-hygiene: ignore completeError reaches the typed sandbox failure and capability diagnostic.
        } on Object catch (error, stackTrace) {
          if (!reply.isCompleted) reply.completeError(error, stackTrace);
        }
      }

      process.messages.listen(
        (payload) {
          if (!active || reply.isCompleted) return;
          try {
            if (payload['type'] == 'tool_rpc') {
              final id = payload['id'];
              final tool = payload['tool'];
              final args = payload['args'];
              if (handler == null ||
                  id is! int ||
                  tool is! String ||
                  args is! Map) {
                throw const FormatException('Invalid sandbox tool RPC');
              }
              late Future<void> rpc;
              rpc =
                  Future<Map<String, Object?>>.sync(
                        () => handler(tool, args.cast<String, Object?>()),
                      )
                      .then<void>(
                        (result) => sendRpcResult(id, result),
                        onError: (Object error, StackTrace stackTrace) {
                          AppLogger.instance.event(
                            error is TimeoutException
                                ? LogEvents.agentCodeObservationTimedOut
                                : LogEvents.agentCodeObservationDegraded,
                            fields: asyncFailureFields(
                              error,
                              source: 'playwright_code_sandbox',
                              operation: 'run',
                              category: 'agent',
                            ),
                          );

                          sendRpcResult(id, {'error': 'Tool RPC failed.'});
                        },
                      )
                      .whenComplete(() {
                        pendingRpc.remove(rpc);
                      });
              pendingRpc.add(rpc);
            } else {
              reply.complete(CodeRunResult.fromPayload(payload));
            }
            // log-hygiene: ignore completeError reports failure to the typed sandbox caller.
          } on Object catch (error, stackTrace) {
            if (!reply.isCompleted) reply.completeError(error, stackTrace);
          }
        },
        onDone: () {
          if (!reply.isCompleted) {
            reply.completeError(
              const FormatException('Sandbox closed before reply'),
            );
          }
        },
        onError: (Object error, StackTrace stackTrace) {
          AppLogger.instance.event(
            error is TimeoutException
                ? LogEvents.agentCodeObservationTimedOut
                : LogEvents.agentCodeObservationDegraded,
            fields: asyncFailureFields(
              error,
              source: 'playwright_code_sandbox',
              operation: 'run',
              category: 'agent',
            ),
          );

          if (!reply.isCompleted) reply.completeError(error, stackTrace);
        },
      );
      if (process.supported) request.onExecutionControl?.call(process);
      process.send({
        'id': 1,
        'code': request.code,
        'inputs': request.inputs.map((f) => f.toPayload()).toList(),
        'chromium': paths.chromium,
        'rpc': handler != null,
        'stdlib': request.stdlibSource,
        'pdf': request.pdfSource,
        'pdfWorker': request.pdfWorkerSource,
        'xlsx': request.xlsxSource,
      });
      final cancellation = request.cancellationSignal?.then<CodeRunResult>(
        (_) => CodeRunResult.cancelled(clock.elapsedMilliseconds),
      );
      final pending = cancellation == null
          ? reply.future
          : Future.any([reply.future, cancellation]);
      final result = handler == null
          ? await bounded<CodeRunResult>(
              pending,
              within: Duration(milliseconds: request.timeoutMs),
              onTimeout: LogEvents.agentCodeSandboxRunTimedOut,
              fields: const {},
            )
          : await waitForCodeRpcDeadline(
              pending,
              timeout: Duration(milliseconds: request.timeoutMs),
              // Supported owners require physical park as well as approval.
              // Unsupported owners retain the trusted approval-only fallback.
              clockPaused: () =>
                  (!process.supported || process.isPaused) &&
                  (clockPaused?.call() ?? false),
              onTimeout: LogEvents.agentCodeSandboxRunTimedOut,
              elapsedTime: rpcElapsedTime,
            );
      return result;
      // log-hygiene: ignore bounded emits agent.code_sandbox_run.timedOut before this typed result.
    } on TimeoutException {
      request.onWorkTimeout?.call();
      return CodeRunResult.timedOut(clock.elapsedMilliseconds);
    } on CodeNativeCleanupDebt {
      rethrow;
    } on CodeSandboxOwnershipException {
      rethrow;
      // log-hygiene: ignore CodeRpcBridge returns this failure to execute_code.
    } on Object {
      return CodeRunResult(
        ok: false,
        result: null,
        console: const [],
        outputFiles: const [],
        elapsedMs: clock.elapsedMilliseconds,
        timedOut: false,
        error: const {
          'name': 'SandboxError',
          'message': 'The code sandbox could not run.',
        },
      );
    } finally {
      active = false;
      request.onAdmissionClosed?.call();
      Object? cleanupFailure;
      StackTrace? cleanupStack;
      try {
        await child?.close();
      } on Object catch (error, stackTrace) {
        cleanupFailure = error;
        cleanupStack = stackTrace;
      }
      await Future.wait(pendingRpc.toList());
      if (cleanupFailure != null) {
        final failedOwner = child!;
        Error.throwWithStackTrace(
          CodeNativeCleanupDebt(
            owner: failedOwner,
            actualRetirement: failedOwner.actualRetirement,
          ),
          cleanupStack!,
        );
      }
    }
  }
}

/// Exactly one fixed parser guardian, retaining even a held startup and close.
final class _PlaywrightPdfHandle implements FixedPdfNativeHandle {
  _PlaywrightPdfHandle(this.paths, this.onReady, this.workBudget) {
    unawaited(
      _reply.future.then<void>(
        (_) {},
        onError: (Object error) {
          AppLogger.instance.event(
            error is TimeoutException
                ? LogEvents.agentCodeObservationTimedOut
                : LogEvents.agentCodeObservationDegraded,
            fields: asyncFailureFields(
              error,
              source: 'playwright_code_sandbox',
              operation: 'initialize',
              category: 'agent',
            ),
          );
        },
      ),
    );
  }
  final PlaywrightCodePaths paths;
  final Duration workBudget;
  final Future<void> Function(CodeSandboxProcessOwner)? onReady;
  CodeSandboxProcessOwner? _owner;
  Future<CodeSandboxProcessOwner>? _opening;
  Future<void>? _closing;
  StreamSubscription<Map<String, dynamic>>? _subscription;
  final _reply = Completer<Map<String, dynamic>>();
  final _retired = Completer<void>();
  var _closed = false;
  @override
  Future<void> get actualRetirement => _retired.future;

  @override
  Future<Map<String, dynamic>> run(
    FixedPdfRequest request,
    FixedPdfPrograms programs,
    void Function(Map<String, dynamic>) acceptChunk,
  ) async {
    // Attach before native launch/cancellation can fail this reply.
    unawaited(
      _reply.future.then<void>(
        (_) {},
        onError: (Object error) {
          AppLogger.instance.event(
            error is TimeoutException
                ? LogEvents.agentCodeObservationTimedOut
                : LogEvents.agentCodeObservationDegraded,
            fields: asyncFailureFields(
              error,
              source: 'playwright_code_sandbox',
              operation: 'run',
              category: 'agent',
            ),
          );
        },
      ),
    );
    final owner = await (_opening = CodeSandboxProcessOwner.start(
      node: paths.node,
      guardian: '${File(paths.helper).parent.path}/code_process_owner.mjs',
      lifetime: workBudget + const Duration(seconds: 60),
      cancellationSignal: request.cancellationSignal,
      fixedPdf: true,
    ));
    _owner = owner;
    if (_closed || owner.cancelledBeforeReady) throw StateError('PDF closed.');
    await onReady?.call(owner);
    if (_closed) throw StateError('PDF closed.');
    request.checkCurrent?.call();
    _subscription = owner.messages.listen(
      (frame) {
        if (_closed || _reply.isCompleted) return;
        try {
          if (frame['type'] == 'pdf_chunk') {
            acceptChunk(frame);
            owner.send({'type': 'pdf_ack', 'index': frame['index']});
          } else if (frame['type'] == 'pdf_done') {
            _reply.complete(frame);
          } else {
            throw const FormatException('Unexpected fixed PDF message.');
          }
          // log-hygiene: ignore the original reply reports this categorical protocol failure to the owned caller.
        } on Object catch (error, stack) {
          if (!_reply.isCompleted) _reply.completeError(error, stack);
        }
      },
      onError: (Object error, StackTrace stack) {
        AppLogger.instance.event(
          error is TimeoutException
              ? LogEvents.agentCodeObservationTimedOut
              : LogEvents.agentCodeObservationDegraded,
          fields: asyncFailureFields(
            error,
            source: 'playwright_code_sandbox',
            operation: 'run',
            category: 'agent',
          ),
        );

        if (!_reply.isCompleted) _reply.completeError(error, stack);
      },
      onDone: () {
        if (!_reply.isCompleted) {
          _reply.completeError(StateError('PDF owner closed.'));
        }
      },
    );
    final payload = programs.payload(request)..['chromium'] = paths.chromium;
    owner.send(payload);
    return _reply.future;
  }

  @override
  Future<void> close() {
    if (_retired.isCompleted) return _retired.future;
    return _closing ??= _close().then<void>(
      (_) {},
      onError: (Object error, StackTrace stack) {
        _closing = null;
        Error.throwWithStackTrace(error, stack);
      },
    );
  }

  void _followRetirement(Future<void> actual) {
    unawaited(
      actual.then<void>((_) {
        if (!_retired.isCompleted) _retired.complete();
      }),
    );
  }

  Future<void> _close() async {
    _closed = true;
    if (!_reply.isCompleted) _reply.completeError(StateError('PDF closed.'));
    final opening = _opening;
    if (opening != null) {
      try {
        _owner ??= await opening;
      } on CodeNativeCleanupDebt catch (debt) {
        _followRetirement(debt.actualRetirement);
        rethrow;
        // log-hygiene: ignore a failed launch with no native debt is already observed by the original run future.
      } on Object {
        // start only reports an ordinary failure after its actual owner close.
      }
    }
    final owner = _owner;
    if (owner != null) _followRetirement(owner.actualRetirement);
    await owner?.close();
    await _subscription?.cancel();
    if (!_retired.isCompleted) _retired.complete();
  }
}
